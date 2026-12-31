#!/usr/bin/env bash
# KibaDE / KibaOS build orchestrator
#
# Always performs the FULL build:
#   source packages (ChromiumOS Ash + kibaosfs) -> Arch build root
#   -> KibaOS rebrand of the Ash/greeter trees -> candidate repo -> ISO.
# Nothing is published (no AUR push, no release upload).
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CI_DIR="${SCRIPT_DIR}/ci"

WORKDIR="${KIBAOS_WORKDIR:-${SCRIPT_DIR}/.build}"
JOBS="${KIBAOS_BOOTSTRAP_JOBS:-$(nproc 2>/dev/null || echo 4)}"
BUILD_USER="${KIBAOS_BUILD_USER:-${SUDO_USER:-}}"

# Where the finished ISO (+ .sha256) is expected. build_4.sh leaves it in /w.
ISO_DEST="${KIBAOS_ISO_DEST:-/w}"
# Same naming as build_4.sh: kibaos-v$RUN_NUM.iso
ISO_NAME="kibaos-v${RUN_NUM:-$(date +%Y%m%d%H%M)}"

NO_DEPS=0
PLAN=0
# Internal only: the root-run full build re-invokes itself unprivileged for the
# Chromium/Ash source compile. Not a user-facing mode.
SOURCE_STAGE="${KIBAOS_INTERNAL_SOURCE_STAGE:-0}"

# Verbose like build_4.sh (set -ex). KIBAOS_TRACE=0 to quiet it.
if [[ "${KIBAOS_TRACE:-1}" == "1" ]]; then
    set -x
fi

log() {
    printf '\n=== %s ===\n' "$*"
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

need() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Missing required command: $1"
}

require_root() {
    [[ "$EUID" -eq 0 ]] ||
        die "KibaOS build requires root. Run: sudo -E ./build-kibaos.sh"
}

require_user() {
    [[ "$EUID" -ne 0 ]] ||
        die "Source compilation must run as an ordinary user."
}

usage() {
    cat <<'EOF'
Usage: sudo -E ./build-kibaos.sh [options]

Always runs the full build and produces kibaos-v$RUN_NUM.iso (+ .sha256).
Nothing is published.

Options:
  --plan          Print the build plan.
  --no-deps       Skip host dependency installation.
  --workdir DIR   Set build directory.
  --jobs N        Set Chromium bootstrap parallelism.
  --help          Show this help.

Environment:
  GPGKEY               Optional. Signing key; a random one is generated per build if unset.
  RUN_NUM              ISO version suffix (default: timestamp).
  KIBAOS_ISO_DEST      Directory the ISO is moved to (default: /w).
  KIBAOS_BUILD_USER    Unprivileged user for the Chromium compile.
  KIBAOS_SKIP_ISO      1 = stop after the signed package repository, with no
                       ISO: installer/build-iso.sh builds the image in the
                       release workflow, and it is the only ISO builder there.
  KIBAOS_REUSE_CHROMIUM_PACKAGE
                       1 = use the chromiumos-ash package already in
                       current-package/pkgdest instead of compiling it.
EOF
}

while (($#)); do
    case "$1" in
        --source-only)
            [[ "$SOURCE_STAGE" == "1" ]] ||
                die "--source-only is no longer a public mode; the build is always full."
            ;;

        --all)
            : # accepted for compatibility; the build is always full
            ;;

        --plan)
            PLAN=1
            ;;

        --no-deps)
            NO_DEPS=1
            ;;

        --workdir)
            (($# >= 2)) || die "Missing --workdir value."
            WORKDIR="$2"
            shift
            ;;

        --jobs)
            (($# >= 2)) || die "Missing --jobs value."
            [[ "$2" =~ ^[1-9][0-9]*$ ]] ||
                die "--jobs must be a positive integer."
            JOBS="$2"
            shift
            ;;

        --help|-h)
            usage
            exit 0
            ;;

        *)
            die "Unknown option: $1"
            ;;
    esac

    shift
done

CHROMIUM_BOOTSTRAP="${WORKDIR}/chromium-bootstrap"
CHROME_SRC="${CHROMIUM_BOOTSTRAP}/src"
DEPOT_TOOLS="${KIBAOS_DEPOT_TOOLS:-${WORKDIR}/depot_tools}"

KIBAOSFS_WORK="${WORKDIR}/kibaosfs-package"
ASH_WORK="${WORKDIR}/current-package"

ARCHROOT="${WORKDIR}/archroot"
OUTPUT_REPO="${KIBAOS_OUTPUT_REPO:-${WORKDIR}/private-repo}"
REBRAND_TOOL="${WORKDIR}/kiba-rebrand"

if (( PLAN )); then
    printf 'Mode: full (always)\n'
    printf 'Workdir: %s\n' "$WORKDIR"
    printf 'Jobs: %s\n' "$JOBS"
    printf 'depot_tools: %s\n' "$DEPOT_TOOLS"
    printf 'ISO: %s/%s.iso\n' "$ISO_DEST" "$ISO_NAME"

    echo "1. Validate package sources."
    echo "2. Install host dependencies."
    echo "3. Build source packages (kibaosfs, ChromiumOS Ash)."
    echo "4. Bootstrap Arch build root."
    echo "5. Build the remaining KibaOS packages."
    echo "6. Assemble minimal ISO rootfs from the built packages (mkarchiso):"
    echo "   rebrand, release branding, boot animation, login session."
    echo "7. Checksum the ISO and move it to ${ISO_DEST}."

    exit 0
fi

mkdir -p "$WORKDIR"
WORKDIR="$(cd "$WORKDIR" && pwd -P)"

CHROMIUM_BOOTSTRAP="${WORKDIR}/chromium-bootstrap"
CHROME_SRC="${CHROMIUM_BOOTSTRAP}/src"
DEPOT_TOOLS="${KIBAOS_DEPOT_TOOLS:-${WORKDIR}/depot_tools}"

KIBAOSFS_WORK="${WORKDIR}/kibaosfs-package"
ASH_WORK="${WORKDIR}/current-package"

ARCHROOT="${WORKDIR}/archroot"
OUTPUT_REPO="${KIBAOS_OUTPUT_REPO:-${WORKDIR}/private-repo}"
REBRAND_TOOL="${WORKDIR}/kiba-rebrand"

export KIBAOS_WORKDIR="$WORKDIR"
export KIBAOS_BOOTSTRAP_JOBS="$JOBS"
export KIBAOS_DEPOT_TOOLS="$DEPOT_TOOLS"
export KIBAOS_BOOTSTRAP_TARGET="$CHROMIUM_BOOTSTRAP"
export CHROME_SRC

check_source_dependencies() {
    local cmd

    for cmd in bash git curl python3 rsync makepkg cargo bsdtar sha256sum; do
        need "$cmd"
    done

    # gclient is installed through depot_tools.
}

check_full_dependencies() {
    local cmd

    for cmd in pacman pacstrap arch-chroot runuser rsync mkarchiso xorriso \
        pacman-key repo-add gpg gpgv git makepkg cargo python3 curl bsdtar \
        sha256sum; do
        need "$cmd"
    done
}

install_host_dependencies() {
    require_root

    log "Installing host build dependencies"

    local -a packages=()
    mapfile -t packages < <(grep -Ev '^[[:space:]]*(#|$)' "${CI_DIR}/host-packages.txt")
    ((${#packages[@]})) || die "No packages listed in ci/host-packages.txt."

    # CI runs this in an image with the same list preinstalled
    # (ci/builder.Dockerfile), so --needed leaves only the delta to download.
    pacman -Syu --needed --noconfirm "${packages[@]}"
}

bootstrap_chromium() {
    require_user

    # A build resumed from a finished Lumen build (KIBAOS_SKIP_CHROMIUM_BUILD=1)
    # takes the checkout the earlier build left and packages the chrome in it.
    # Fetching the branch again could move the tree under that chrome, so the
    # checkout is used as it stands; the patch series in it is the one whose
    # build produced the binary being packaged.
    if [[ "${KIBAOS_SKIP_CHROMIUM_BUILD:-0}" == "1" ]]; then
        [[ -x "${CHROME_SRC}/out/Ash/chrome" ]] ||
            die "KIBAOS_SKIP_CHROMIUM_BUILD=1, but ${CHROME_SRC}/out/Ash/chrome is missing or not executable."
        log "Using the existing Lumen checkout at ${CHROME_SRC}"
        return
    fi

    log "Bootstrapping depot_tools"

    mkdir -p "$(dirname "$DEPOT_TOOLS")"

    if [[ ! -d "${DEPOT_TOOLS}/.git" ]]; then
        log "Cloning official Chromium depot_tools"

        if [[ -d "$DEPOT_TOOLS" ]] &&
           [[ -n "$(ls -A "$DEPOT_TOOLS" 2>/dev/null)" ]]; then
            die "depot_tools path exists but is not a Git checkout: $DEPOT_TOOLS"
        fi

        git clone \
            https://chromium.googlesource.com/chromium/tools/depot_tools.git \
            "$DEPOT_TOOLS"
    else
        log "Existing depot_tools checkout detected"

        git -C "$DEPOT_TOOLS" fetch origin
    fi

    [[ -f "${DEPOT_TOOLS}/gclient" ]] ||
        die "depot_tools checkout is incomplete: gclient is missing."

    export PATH="${DEPOT_TOOLS}:${PATH}"

    log "Verifying depot_tools"

    command -v gclient >/dev/null 2>&1 ||
        die "gclient is unavailable after depot_tools bootstrap."

    log "depot_tools ready"

    log "Bootstrapping latest Lumen source"

    KIBAOS_DEPOT_TOOLS="$DEPOT_TOOLS" \
    PATH="${DEPOT_TOOLS}:${PATH}" \
        bash "${CI_DIR}/bootstrap-chromium-src.sh" \
            --target "$CHROMIUM_BOOTSTRAP" \
            --run \
            --verify-series

    [[ -d "${CHROME_SRC}/.git" ]] ||
        die "Chromium checkout was not created at ${CHROME_SRC}."

    log "Chromium checkout ready"

    git -C "$CHROME_SRC" rev-parse HEAD
}

build_source_packages() {
    require_user
    check_source_dependencies

    # A reused Chromium build artifact (KIBAOS_REUSE_CHROMIUM_PACKAGE=1) puts
    # the finished chromiumos-ash package in ASH_WORK/pkgdest. The Lumen
    # checkout and depot_tools are not there, and nothing needs them: the
    # package is not rebuilt, it is only checked against the version this
    # tree's PKGBUILD names and carried on with kibaosfs into artifacts.
    local reuse_chromium=${KIBAOS_REUSE_CHROMIUM_PACKAGE:-0}
    if [[ "$reuse_chromium" == "1" ]]; then
        local pkgver pkgrel
        local -a found=()
        pkgver=$(awk -F= '$1 == "pkgver" {print $2; exit}' "${SCRIPT_DIR}/chromiumos-ash/PKGBUILD")
        pkgrel=$(awk -F= '$1 == "pkgrel" {print $2; exit}' "${SCRIPT_DIR}/chromiumos-ash/PKGBUILD")
        mapfile -t found < <(find "$ASH_WORK/pkgdest" -maxdepth 1 -type f \
            -name "chromiumos-ash-${pkgver}-${pkgrel}-x86_64.pkg.tar.*" ! -name '*.sig' \
            -printf '%p\n' 2>/dev/null | LC_ALL=C sort)
        (( ${#found[@]} == 1 )) ||
            die "KIBAOS_REUSE_CHROMIUM_PACKAGE=1 needs exactly one chromiumos-ash-${pkgver}-${pkgrel} package in ${ASH_WORK}/pkgdest, found ${#found[@]}."
        log "Reusing chromiumos-ash package ${found[0]}"
    else
        bootstrap_chromium
    fi

    log "Building kibaosfs"

    mkdir -p "$KIBAOSFS_WORK"

    KIBAOS_WORKDIR="$KIBAOSFS_WORK" \
        bash "${CI_DIR}/build-kibaosfs-package.sh"

    if [[ "$reuse_chromium" == "1" ]]; then
        log "Skipping the ChromiumOS Ash package build (reused)"
    else
        log "Building ChromiumOS Ash"

        mkdir -p "$ASH_WORK"

        CHROME_SRC="$CHROME_SRC" \
        KIBAOS_WORKDIR="$ASH_WORK" \
            bash "${CI_DIR}/build-current-chromiumos-ash-package.sh"
    fi

    log "Collecting source package artifacts"

    local -a artifacts=()

    mapfile -t artifacts < <(
        # makepkg splits a debug package out of each recipe; the release set
        # has no debug names and the artifact count here is the two source
        # packages, not four.
        find \
            "${KIBAOSFS_WORK}/pkgdest" \
            "${ASH_WORK}/pkgdest" \
            -maxdepth 1 \
            -type f \
            -name '*.pkg.tar.*' \
            ! -name '*-debug-*.pkg.tar.*' \
            ! -name '*.sig' \
            -print |
            LC_ALL=C sort
    )

    local count="${#artifacts[@]}"

    (( count == 2 )) ||
        die "Expected two source packages, found ${count}."

    mkdir -p "${WORKDIR}/artifacts"

    cp -f "${artifacts[@]}" "${WORKDIR}/artifacts/"

    log "Source packages ready"

    printf 'Artifacts: %s/artifacts\n' "$WORKDIR"
}

check_full_sources() {
    local missing=()
    local pkg

    [[ -f "${SCRIPT_DIR}/installer/expected-packages.txt" ]] ||
        die "Missing installer/expected-packages.txt."

    while IFS= read -r pkg; do
        [[ -z "$pkg" || "$pkg" == \#* ]] && continue

        [[ "$pkg" == "kibaosfs" ]] && continue
        [[ "$pkg" == "chromiumos-ash" ]] && continue

        if [[ ! -f "${SCRIPT_DIR}/${pkg}/PKGBUILD" ]]; then
            missing+=("$pkg")
        fi
    done < "${SCRIPT_DIR}/installer/expected-packages.txt"

    if ((${#missing[@]})); then
        printf 'Missing package sources:\n' >&2
        printf '  %s\n' "${missing[@]}" >&2
        die "Restore the missing package sources before a full build."
    fi
}

# The key this build signs with. A release build passes the release key in
# GPGKEY; otherwise one is generated for this build alone.
#
# The keyring stays root-owned. The compile stage runs as the unprivileged
# build user over source fetched from a moving branch, and it is never given
# the key, its path or its ownership: packages, the kibaos-core repository and
# the ISO are signed afterwards, from the finished artifacts, by
# ci/sign-release-artifacts.sh. That separation is the point of this
# function returning a fingerprint rather than exporting a usable keyring.
generate_build_signing_key() {
    need gpg

    # Outside the work directory on purpose: the work directory is handed to
    # the unprivileged build user, who could otherwise replace the keyring the
    # root signing pass is about to use.
    local gnupghome="${KIBAOS_SIGNING_HOME:-/root/kibaos-signing}"

    if [[ -z "${GPGKEY:-}" ]]; then
        log "Generating ephemeral build signing key"

        rm -rf "$gnupghome"
        install -d -m 700 "$gnupghome"
        export GNUPGHOME="$gnupghome"
        KIBAOS_GENERATED_SIGNING_KEY=1
        export KIBAOS_GENERATED_SIGNING_KEY

        gpg --batch --pinentry-mode loopback --passphrase '' \
            --quick-gen-key "KibaOS build $(date -u +%Y%m%d%H%M%S) <build@kibaos.invalid>" \
            ed25519 sign never >/dev/null 2>&1 ||
            die "Failed to generate build signing key."

        GPGKEY="$(gpg --batch --with-colons --list-secret-keys |
            awk -F: '/^fpr:/ {print $10; exit}')"

        [[ -n "$GPGKEY" ]] ||
            die "Could not read fingerprint of generated build key."
    else
        log "Using GPGKEY from environment: $GPGKEY"
        # Whatever the caller named (a fingerprint, a key id, a UID), the rest
        # of the build needs the full fingerprint the signing pass matches on.
        GPGKEY="$(gpg --batch --with-colons --list-secret-keys "$GPGKEY" 2>/dev/null |
            awk -F: '/^fpr:/ {print $10; exit}')"
        [[ -n "$GPGKEY" ]] ||
            die "GPGKEY does not name a secret key in the current keyring."
    fi

    GPGKEY="${GPGKEY//[[:space:]]/}"
    GPGKEY="${GPGKEY^^}"
    export GPGKEY

    # The public half and the fingerprint are what the package build and the
    # image use to check signatures. Neither carries anything secret.
    KIBAOS_REPO_KEYRING="${KIBAOS_REPO_KEYRING:-${WORKDIR}/kibaos-release.gpg}"
    KIBAOS_REPO_FINGERPRINT="$GPGKEY"
    export KIBAOS_REPO_KEYRING KIBAOS_REPO_FINGERPRINT

    mkdir -p "$(dirname "$KIBAOS_REPO_KEYRING")"
    gpg --batch --export "$GPGKEY" >"$KIBAOS_REPO_KEYRING" ||
        die "Could not export the public signing key."
    chmod 644 "$KIBAOS_REPO_KEYRING"
    [[ -s "$KIBAOS_REPO_KEYRING" ]] ||
        die "The exported public signing key is empty."
}

run_source_as_builder() {
    require_root

    [[ -n "$BUILD_USER" ]] ||
        die "Set KIBAOS_BUILD_USER or invoke through sudo."

    id "$BUILD_USER" >/dev/null 2>&1 ||
        die "Build user does not exist: $BUILD_USER"

    [[ "$(id -u "$BUILD_USER")" -ne 0 ]] ||
        die "Build user must not be root."

    install -d \
        -o "$(id -u "$BUILD_USER")" \
        -g "$(id -g "$BUILD_USER")" \
        "$WORKDIR"

    # Nothing signing-related is handed over. The keyring stays root-owned at
    # ${KIBAOS_SIGNING_HOME:-/root/kibaos-signing} (mode 700) and the compile
    # stage gets neither GPGKEY nor GNUPGHOME; if it is a release key it
    # belongs to the finished artifact pass, not to code fetched from a moving
    # branch.

    # env -u, not a shorter list: runuser keeps the caller's environment, so
    # merely not naming GPGKEY would still pass it on.
    runuser -u "$BUILD_USER" -- env \
        -u GPGKEY -u GNUPGHOME -u KIBAOS_REPO_KEYRING \
        -u KIBAOS_REPO_FINGERPRINT -u KIBAOS_GENERATED_SIGNING_KEY \
        KIBAOS_INTERNAL_SOURCE_STAGE=1 \
        KIBAOS_WORKDIR="$WORKDIR" \
        KIBAOS_BOOTSTRAP_JOBS="$JOBS" \
        KIBAOS_DEPOT_TOOLS="$DEPOT_TOOLS" \
        KIBAOS_BOOTSTRAP_TARGET="$CHROMIUM_BOOTSTRAP" \
        KIBAOS_REUSE_CHROMIUM_PACKAGE="${KIBAOS_REUSE_CHROMIUM_PACKAGE:-0}" \
        bash "${SCRIPT_DIR}/build-kibaos.sh" \
            --source-only \
            --no-deps \
            --workdir "$WORKDIR" \
            --jobs "$JOBS"
}

# ---------------------------------------------------------------------------
# ISO assembly (mkarchiso), ported from build_4.sh.
#
# The ISO rootfs is MINIMAL: base + kernel + archiso/plymouth hooks, plus only
# the KibaOS packages named in installer/expected-packages.txt, installed from
# the locally built package files (no repo). Everything KibaOS-specific that build_4.sh did
# in customize_airootfs.sh (rebrand, release branding, boot animation, login
# session) is staged as numbered payloads and run inside the image at build time.
# ---------------------------------------------------------------------------
ISO_PROFILE="${WORKDIR}/iso-profile"
ISO_WORK="${WORKDIR}/iso-work"
ISO_OUT="${WORKDIR}/iso-out"
ISO_AIROOTFS="${ISO_PROFILE}/airootfs"
ISO_FILE="${ISO_OUT}/kibaos.iso"

# No repo: the KibaOS packages are installed into the image straight from the
# package files the build produced (pacman -U), newest version of each name.
collect_kibaos_packages() {
    local dest="$1"
    local pkg f name ver cur
    local -A best_file=() best_ver=()
    local -a files=()

    mapfile -t files < <(
        find "$OUTPUT_REPO" "${WORKDIR}/artifacts" -type f -name '*.pkg.tar.*' \
            ! -name '*.sig' -print 2>/dev/null | LC_ALL=C sort
    )

    for f in "${files[@]}"; do
        read -r name ver < <(pacman -Qp "$f" 2>/dev/null) || continue
        [[ -n "${name:-}" ]] || continue
        cur="${best_ver[$name]:-}"
        if [[ -z "$cur" ]] || (( $(vercmp "$ver" "$cur") > 0 )); then
            best_ver[$name]="$ver"
            best_file[$name]="$f"
        fi
    done

    mkdir -p "$dest"

    while IFS= read -r pkg; do
        [[ -z "$pkg" || "$pkg" == \#* ]] && continue

        [[ -n "${best_file[$pkg]:-}" ]] ||
            die "No built package found for ${pkg} (looked in ${OUTPUT_REPO} and ${WORKDIR}/artifacts)."

        # The package and the signature made after the build. The image
        # verifies both before pacman installs anything.
        cp -f "${best_file[$pkg]}" "$dest/"
        [[ -f "${best_file[$pkg]}.sig" ]] ||
            die "No signature for ${pkg} (${best_file[$pkg]}); refusing to ship an unverifiable package."
        cp -f "${best_file[$pkg]}.sig" "$dest/"
    done <"${SCRIPT_DIR}/installer/expected-packages.txt"
}

# Overwrite files for the image: written straight into airootfs.
brand_airootfs() {
    local root="$ISO_AIROOTFS"

    log "Applying KibaOS system release branding"

    mkdir -p "${root}/etc"

    cat >"${root}/etc/os-release" <<'OSRELEASE'
NAME="KibaOS"
PRETTY_NAME="KibaOS"
ID=kibaos
BUILD_ID=rolling
VENDOR_NAME="Kiba Labs"
ANSI_COLOR="1;36"
HOME_URL="https://kibaos.com"
DOCUMENTATION_URL="https://github.com/KibaLabsLLC/KibaOS/blob/main/WIKI.md"
LOGO=kibaos
OSRELEASE

    # build_4.sh has no lsb-release; generated from the same values.
    cat >"${root}/etc/lsb-release" <<'LSBRELEASE'
DISTRIB_ID=KibaOS
DISTRIB_RELEASE=rolling
DISTRIB_DESCRIPTION="KibaOS"
LSBRELEASE

    cat >"${root}/etc/environment" <<'ENV'
KIBAOS_VERSION=rolling
KIBAOS_VENDOR="Kiba Labs, LLC"
ENV

    cat >"${root}/etc/issue" <<'ISSUE'

  ██╗  ██╗██╗██████╗  █████╗  ██████╗ ███████╗
  ██║ ██╔╝██║██╔══██╗██╔══██╗██╔═══██╗██╔════╝
  █████╔╝ ██║██████╔╝███████║██║   ██║███████╗
  ██╔═██╗ ██║██╔══██╗██╔══██║██║   ██║╚════██║
  ██║  ██╗██║██████╔╝██║  ██║╚██████╔╝███████║
  ╚═╝  ╚═╝╚═╝╚═════╝ ╚═╝  ╚═╝ ╚═════╝ ╚══════╝

  KibaOS by Kiba Labs, LLC
  Live session: user=liveuser  password=live
  Install: click the desktop icon or run  install
ISSUE

    cat >"${root}/etc/motd" <<'MOTD'
Welcome to KibaOS
MOTD
}

# Rebrand AuraDE -> KibaOS and set the tagline. The old raw grep|sed could not
# see names inside gzip/brotli-compressed .pak entries or UTF-16 strings, which
# is where the "Welcome to AuraDE" OOBE title lives. This walks paks properly.
write_rebrand_tool() {
    local dest="$1"

    install -d "$(dirname "$dest")"

    cat >"$dest" <<'KIBAREBRAND'
#!/usr/bin/env python3
"""Rebrand AuraDE -> KibaOS everywhere it can hide, and set the tagline.

Handles what a raw `grep -F | sed` cannot see:
  * .pak resource bundles (v5): entries are gzip/brotli compressed, so the
    name is invisible until decompressed. Entries are rewritten and the pak is
    rebuilt (ids, aliases and entry order unchanged, verified before writing).
  * UTF-16LE strings (Chromium keeps many as char16_t).
  * Only the display spelling "AuraDE" (never AURADE_* env vars or *Aurade* identifiers).
  * "Arch Linux", "Chromium OS", "ChromiumOS" and "Linux" -> "KibaOS", but ONLY inside the AuraDE
    trees (AURA_ROOTS: chromiumos-ash incl. the chrome binary, and the greeter), never
    under /usr/share or /opt generally. Applies to text, pak entries and ELF binaries.
    Whole-token matches only: identifiers, paths, "GNU/Linux", "Linux-syscall-note" and
    user-agent strings ("X11; Linux x86_64") are left alone.
Name swaps are same length (6 chars) so ELF binaries stay valid; the tagline is
only rewritten in paks and text files, where length may change.
"""
import gzip, os, re, struct, sys

# Display name ONLY. AURADE_* are environment variables read by the session scripts and
# *Aurade* (requestAuradeNetworkApps, onAuradeUpdateClick_ ...) are identifiers shared
# between the WebUI JS and the browser binary: renaming either breaks things.
NAME = [("AuraDE", "KibaOS")]
TAGLINES_OLD = ["Fast. Secure. Effortless."]
TAGLINE_NEW = "Fast. Simple. Limitless."
BROTLI_MAGIC = b"\x1e\x9b"
try:
    import brotli
except Exception:
    brotli = None

stats = {"paks": 0, "entries": 0, "files": 0, "skipped": [], "elf_patched": 0, "elf_too_long": {}}

# Terms rewritten to KibaOS inside the AuraDE trees only. ORDER MATTERS: "Arch Linux"
# must go before "Linux" or it would come out as "Arch KibaOS".
EXTRA = [("Arch Linux", "KibaOS"), ("Chromium OS", "KibaOS"), ("ChromiumOS", "KibaOS"), ("Linux", "KibaOS")]
AURA_ROOTS = ("/usr/lib/chromiumos-ash/", "/usr/lib/kibaos-greeter/")

def _extra_rx(old, enc, binary):
    o = re.escape(old.encode(enc))
    if enc == "utf-8":
        pre = rb"(?<![A-Za-z0-9_/.\-])"
        post = rb"(?![A-Za-z0-9_/\-]|\.[a-z])"
        if old == "Linux":  # leave user-agent style "X11; Linux x86_64" alone
            pre += rb"(?<!; )"
            post += rb"(?! (?:x86_64|i[3-6]86|aarch64|armv\d))"
        Q = rb"[\'\"`]"  # skip a bare quoted 'Linux' (JS platform checks like ua.includes('Linux'))
        body = rb"(?:(?<!" + Q + rb")" + o + rb"|(?<=" + Q + rb")" + o + rb"(?!" + Q + rb"))"
        tail = rb"(?=\x00)"
    else:
        pre = rb"(?<![A-Za-z0-9_/.\-]\x00)"
        post = rb"(?![A-Za-z0-9_/\-]\x00|\.\x00[a-z]\x00)"
        body = o
        tail = rb"(?=\x00\x00)"
    # In a binary the replacement is padded with NULs, which is only correct when the
    # match runs to the end of a NUL-terminated string, so require the terminator.
    return re.compile(pre + (o if binary else body) + (tail if binary else post))

_RX = {}
def extra_rx(old, enc, binary):
    k = (old, enc, binary)
    if k not in _RX:
        _RX[k] = _extra_rx(old, enc, binary)
    return _RX[k]

def has_extra(d):
    return any(old.encode(e) in d for old, _ in EXTRA for e in ("utf-8", "utf-16-le"))

def in_aura(path):
    return os.path.abspath(path).startswith(AURA_ROOTS)

def is_text_blob(raw):
    return b"\x00" not in raw[:8192] and not raw.startswith(
        (b"\x7fELF", b"\x89PNG", b"GIF8", b"\xff\xd8", b"wOFF", b"wOF2", b"RIFF", b"\x00asm"))

def swap_extra(b, binary, path=""):
    """Arch Linux / ChromiumOS / Linux -> KibaOS. Text: any length. ELF: only where the
    replacement is not longer (NUL-padded); longer ones are counted and reported."""
    out = b
    for old, new in EXTRA:
        for enc in ("utf-8", "utf-16-le"):
            o, n = old.encode(enc), new.encode(enc)
            if o not in out:
                continue
            rx = extra_rx(old, enc, binary)
            if binary and len(n) > len(o):
                c = len(rx.findall(out))
                if c:
                    stats["elf_too_long"][(path, old)] = stats["elf_too_long"].get((path, old), 0) + c
                continue
            rep = n + b"\x00" * (len(o) - len(n)) if binary else n
            out, c = rx.subn(lambda m, r=rep: r, out)
            if binary:
                stats["elf_patched"] += c
    return out

def swap(b, tagline):
    """Replace in UTF-8 and UTF-16LE; returns (new_bytes, changed)."""
    out = b
    pairs = list(NAME)
    if tagline:
        pairs.extend((t, TAGLINE_NEW) for t in TAGLINES_OLD)
    for old, new in pairs:
        for enc in ("utf-8", "utf-16-le"):
            o, n = old.encode(enc), new.encode(enc)
            if o in out:
                out = out.replace(o, n)
    return out, out != b

# ---- OOBE welcome-screen art ------------------------------------------------
# The welcome page stacks a static first frame (iron-icon oobe-illos:connect-illo)
# under a Lottie player (welcome_screen_animation.json). There is no file to swap:
# both are pak entries and the SVG/Lottie are themed vector art. So: (1) the page
# markup is edited to show a plain <img> of /images/cfm/welcome.svg instead (the
# JS looks the Lottie element up with querySelector + instanceof, so removing it
# is safe), and (2) that SVG resource -- identified by content, ids move between
# builds -- is replaced with one that wraps the KibaOS start-screen banner (a data:
# URI inside an SVG-as-image is not subject to the page CSP).
#
# The banner is assets/system/929285759_1692821735680213_872810903170339436_n.webp
# (2560x960). It is embedded here because this tool is staged on its own into the
# image (/usr/local/bin/kiba-rebrand) and has no repository to read when the
# pacman hook re-runs it on a package upgrade.
WELCOME_ART_B64 = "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AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABkcGFkMkIAAPZYQAvF1jljN9xn+xzVQnN2/AHDe5HQ3WR4UhpqftSR3SYBpYrYvpafvmJvaO5kapSK43hOhtnEoc88NCDxmIGfcXMAAALianVtYgAAACdqdW1kYzJjbAARABCAAACqADibcQNjMnBhLmNsYWltLnYyAAAAArNjYm9ypmppbnN0YW5jZUlEeCQ4ZTU1YTQxMi1jZTNjLTI2MmYtNTMwYy00NGViZDJjNTU1YmV0Y2xhaW1fZ2VuZXJhdG9yX2luZm+iZG5hbWV1TWV0YSBNZWRpYSBGb3VuZGF0aW9ua3NwZWNWZXJzaW9uZTIuNC4wcmNyZWF0ZWRfYXNzZXJ0aW9uc4SiY3VybHgtc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5pbmdyZWRpZW50LnYzZGhhc2hYIFxl8RKWcwl9wWl/WIC4F8ZYDAHVOo6Bo5V7gdE9yxC+omN1cmx4MHNlbGYjanVtYmY9YzJwYS5hc3NlcnRpb25zL2MycGEuaW5ncmVkaWVudC52M19fMWRoYXNoWCCqrs/Jy+Ts6GtD4DR+tQ3mzCT7DA3K9sCRTsD15C+jc6JjdXJseCpzZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmFjdGlvbnMudjJkaGFzaFggKIvnIQwohhksGnXDsdpSC7GXeEIZDcazuczkUo2PGnSiY3VybHgpc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5oYXNoLmRhdGFkaGFzaFggYCAOv3ba75n8pnY8DP9C5qi/Vhmn9AxQvmkcQMr0eMJzZ2F0aGVyZWRfYXNzZXJ0aW9uc4GiY3VybHhHc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvY29tLm1ldGEuZ2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2UubWV0YWRhdGFkaGFzaFgg0w2RtGFXoYfUyKQHWIFxkKGSEtOieUU6esZxsqxJyxxpc2lnbmF0dXJleBlzZWxmI2p1bWJmPWMycGEuc2lnbmF0dXJlY2FsZ2ZzaGEyNTYAAAYRanVtYgAAAClqdW1kYzJhcwARABCAAACqADibcQNjMnBhLmFzc2VydGlvbnMAAAABrmp1bWIAAABeanVtZGpzb24AEQAQgAAAqgA4m3ETY29tLm1ldGEuZ2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2UubWV0YWRhdGEAAAAAGGMyc2gZCXNniJsKGV3unKhhkrjcAAABSGpzb257IkBjb250ZXh0Ijp7IkB2b2NhYiI6InRhZzptZXRhLmNvbSwyMDI2OmMycGE6Z2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2U6IiwibWV0YSI6InRhZzptZXRhLmNvbSwyMDI2OmMycGE6Z2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2U6In0sIkB0eXBlIjoibWV0YTpHZW5lcmF0ZWRNZWRpYVByb3ZlbmFuY2UiLCJtZXRhOnByb3ZlbmFuY2VVcm4iOiJ1cm46dXVpZDo4ZDhhNTYxMi1mZTRkLTQxMjItYjhlMS0wYjNiNGFjODYyMmIiLCJtZXRhOnNjaGVtYSI6ImNvbS5tZXRhLmdlbmVyYXRlZC1tZWRpYS1wcm92ZW5hbmNlIiwibWV0YTpzY2hlbWFWZXJzaW9uIjoxfQAAALRqdW1iAAAAQGp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuaGFzaC5kYXRhAAAAABhjMnNopC5phHTjnfkLVgaYXhL5tgAAAGxjYm9ypGpleGNsdXNpb25zgaJlc3RhcnQaAAIYNmZsZW5ndGgZTL9jYWxnZnNoYTI1NmRoYXNoWCBJuTzdhE0Rk43UYPxy8273RAg9I3RRKzOamtty4OdDQ2NwYWRKAAAAAAAAAAAAAAAAAlBqdW1iAAAAQWp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuYWN0aW9ucy52MgAAAAAYYzJzaAQhZ4+Ig+nMA52MmnSHKHQAAAIHY2JvcqJnYWN0aW9uc4KkZmFjdGlvbmtjMnBhLm9wZW5lZG1zb2Z0d2FyZUFnZW50omRuYW1lZ01ldGEgQUlndmVyc2lvbmExanBhcmFtZXRlcnOha2luZ3JlZGllbnRzgaJjdXJseC1zZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmluZ3JlZGllbnQudjNkaGFzaFggXGXxEpZzCX3BaX9YgLgXxlgMAdU6joGjlXuB0T3LEL5kd2hlbsB0MjAyNi0xMS0yOVQyMjozODowMFqkZmFjdGlvbmtjMnBhLmVkaXRlZHFkaWdpdGFsU291cmNlVHlwZXhTaHR0cDovL2N2LmlwdGMub3JnL25ld3Njb2Rlcy9kaWdpdGFsc291cmNldHlwZS9jb21wb3NpdGVXaXRoVHJhaW5lZEFsZ29yaXRobWljTWVkaWFtc29mdHdhcmVBZ2VudKJkbmFtZWdNZXRhIEFJZ3ZlcnNpb25hMWpwYXJhbWV0ZXJzoWtpbmdyZWRpZW50c4GiY3VybHgwc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5pbmdyZWRpZW50LnYzX18xZGhhc2hYIKquz8nL5Ozoa0PgNH61DebMJPsMDcr2wJFOwPXkL6NzcmFsbEFjdGlvbnNJbmNsdWRlZPUAAACYanVtYgAAAEdqdW1kY2JvcgARABCAAACqADibcRNjMnBhLmluZ3JlZGllbnQudjNfXzEAAAAAGGMyc2jcUTP2kw/mATefR4zxbBNSAAAASWNib3KjaGRjOnRpdGxlbFNvdXJjZSBhc3NldGlkYzpmb3JtYXRqaW1hZ2UvanBlZ2xyZWxhdGlvbnNoaXBnaW5wdXRUbwAAAJZqdW1iAAAARGp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuaW5ncmVkaWVudC52MwAAAAAYYzJzaFm+SryFhmx7PgrB4aByGIAAAABKY2JvcqNoZGM6dGl0bGVsU291cmNlIGFzc2V0aWRjOmZvcm1hdGppbWFnZS9qcGVnbHJlbGF0aW9uc2hpcGhwYXJlbnRPZgAAUhlqdW1iAAAAR2p1bWRjMm1hABEAEIAAAKoAOJtxA3VybjpjMnBhOjkzZWY4YzU4LTIwYjgtOGU0MS03NTU4LTRhMTc1YjIxYzk2MAAAAENXanVtYgAAAChqdW1kYzJjcwARABCAAACqADibcQNjMnBhLnNpZ25hdHVyZQAAAEMnY2JvctKEWQKtogEmGCFZAqUwggKhMIICRqADAgECAgYgJhACAgIwCgYIKoZIzj0EAwIwgZgxCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMRMwEQYDVQQHDApNZW5sbyBQYXJrMQ0wCwYDVQQKDARNZXRhMScwJQYDVQQLDB5NZXRhIE1lZGlhIFByb2Nlc3NpbmcgU2VydmljZXMxJzAlBgNVBAMMHk1ldGEgTWVkaWEgUHJvY2Vzc2luZyBTZXJ2aWNlczAeFw0yNjEwMDIyMjAxNTNaFw0yNzEwMDIyMjAxNTNaMIGYMQswCQYDVQQGEwJVUzETMBEGA1UECAwKQ2FsaWZvcm5pYTETMBEGA1UEBwwKTWVubG8gUGFyazENMAsGA1UECgwETWV0YTEnMCUGA1UECwweTWV0YSBNZWRpYSBQcm9jZXNzaW5nIFNlcnZpY2VzMScwJQYDVQQDDB5NZXRhIE1lZGlhIFByb2Nlc3NpbmcgU2VydmljZXMwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATT0QLJK894mm6H+yBswxMB3P7utU9leKTnWwR1//CdaOS4sJKGM83Z9zo7PItb5qk0ombrbg+pZ4Gee8HEk7HIo3oweDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDAYBgNVHSUBAf8EDjAMBgorBgEEAYPoXgIBMB0GA1UdDgQWBBRPzzpQDTp8ztrWhXfjxmyuBR/BAzAfBgNVHSMEGDAWgBSyDvV9GVzdhpXvpjLAJsyBCFZO+zAKBggqhkjOPQQDAgNJADBGAiEAjmvfhqK2osAvYwUQvj3elI8Ad1LcV82HIinddtzev8ICIQDo1FCRQbVngzpJxC30p9LqGUc/GRvGFjCV177Fg5hduaJjcGFkWUAaAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAZHBhZDJCAAD2WEDjrqYuQMHy1AGEcMdvFd7p0XfJZcvU4GFpCOx75qL6Zjn0t8+lh76jup9tRSU1TLYDZPUZWden2zoE/9JOybrGAAAChGp1bWIAAAAnanVtZGMyY2wAEQAQgAAAqgA4m3EDYzJwYS5jbGFpbS52MgAAAAJVY2JvcqZqaW5zdGFuY2VJRHgkMTcyYThjODEtMDM2NC1kZmZlLTNlMzQtNDU1OWJkZDVhOTE3dGNsYWltX2dlbmVyYXRvcl9pbmZvomRuYW1ldU1ldGEgTWVkaWEgRm91bmRhdGlvbmtzcGVjVmVyc2lvbmUyLjQuMHJjcmVhdGVkX2Fzc2VydGlvbnODomN1cmx4LXNlbGYjanVtYmY9YzJwYS5hc3NlcnRpb25zL2MycGEuaW5ncmVkaWVudC52M2RoYXNoWCBT0zIhu3TUVEliiagv7TOz2jMzBjErOPOCmf/FmGb9raJjdXJseCpzZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmFjdGlvbnMudjJkaGFzaFggrhbuz5VzRhewXl7WJuZyzaxtl3LXGNlC9mezsOdexg6iY3VybHgpc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5oYXNoLmRhdGFkaGFzaFggaShTE7XjYP64scWZ5jmSMkDbmRxxV2Td97FlYwhbwV5zZ2F0aGVyZWRfYXNzZXJ0aW9uc4GiY3VybHhHc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvY29tLm1ldGEuZ2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2UubWV0YWRhdGFkaGFzaFgg+wHtcI8SlRkR5Ql7iQgcYJloukCsArKSr8HxMmNazstpc2lnbmF0dXJleBlzZWxmI2p1bWJmPWMycGEuc2lnbmF0dXJlY2FsZ2ZzaGEyNTYAAAvvanVtYgAAAClqdW1kYzJhcwARABCAAACqADibcQNjMnBhLmFzc2VydGlvbnMAAAABrmp1bWIAAABeanVtZGpzb24AEQAQgAAAqgA4m3ETY29tLm1ldGEuZ2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2UubWV0YWRhdGEAAAAAGGMyc2hCQtxmxkb/IqmsX3F08AxDAAABSGpzb257IkBjb250ZXh0Ijp7IkB2b2NhYiI6InRhZzptZXRhLmNvbSwyMDI2OmMycGE6Z2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2U6IiwibWV0YSI6InRhZzptZXRhLmNvbSwyMDI2OmMycGE6Z2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2U6In0sIkB0eXBlIjoibWV0YTpHZW5lcmF0ZWRNZWRpYVByb3ZlbmFuY2UiLCJtZXRhOnByb3ZlbmFuY2VVcm4iOiJ1cm46dXVpZDo4YzBmNWNjNi03OWFmLTQ4NzUtOGNlZi03MGYzNDFkYTRhMTUiLCJtZXRhOnNjaGVtYSI6ImNvbS5tZXRhLmdlbmVyYXRlZC1tZWRpYS1wcm92ZW5hbmNlIiwibWV0YTpzY2hlbWFWZXJzaW9uIjoxfQAAALRqdW1iAAAAQGp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuaGFzaC5kYXRhAAAAABhjMnNoTAqY1cr7JuaGTvO+Q8yvKwAAAGxjYm9ypGpleGNsdXNpb25zgaJlc3RhcnQaAAJvPmZsZW5ndGgZnthjYWxnZnNoYTI1NmRoYXNoWCAVngvRsQ0cuiiqWWI8JOc9q13ZZwbbDNeZc8YDz0q8+mNwYWRKAAAAAAAAAAAAAAAAAdlqdW1iAAAAQWp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuYWN0aW9ucy52MgAAAAAYYzJzaLR7G755NxLQv5DA31uKsP8AAAGQY2JvcqJnYWN0aW9uc4KkZmFjdGlvbmtjMnBhLm9wZW5lZG1zb2Z0d2FyZUFnZW50omRuYW1lZ01ldGEgQUlndmVyc2lvbmExanBhcmFtZXRlcnOha2luZ3JlZGllbnRzgaJjdXJseC1zZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmluZ3JlZGllbnQudjNkaGFzaFggU9MyIbt01FRJYomoL+0zs9ozMwYxKzjzgpn/xZhm/a1kd2hlbsB0MjAyNi0xMS0yOVQyMjozODowMFqjZmFjdGlvbmtjMnBhLmVkaXRlZHFkaWdpdGFsU291cmNlVHlwZXhTaHR0cDovL2N2LmlwdGMub3JnL25ld3Njb2Rlcy9kaWdpdGFsc291cmNldHlwZS9jb21wb3NpdGVXaXRoVHJhaW5lZEFsZ29yaXRobWljTWVkaWFtc29mdHdhcmVBZ2VudKJkbmFtZWdNZXRhIEFJZ3ZlcnNpb25hMXJhbGxBY3Rpb25zSW5jbHVkZWT1AAAHg2p1bWIAAABEanVtZGNib3IAEQAQgAAAqgA4m3ETYzJwYS5pbmdyZWRpZW50LnYzAAAAABhjMnNoiNgo/gE9Rtv0LYoLZdPlqwAABzdjYm9ypmhkYzp0aXRsZWxTb3VyY2UgYXNzZXRpZGM6Zm9ybWF0amltYWdlL3dlYnBscmVsYXRpb25zaGlwaHBhcmVudE9mcXZhbGlkYXRpb25SZXN1bHRzoW5hY3RpdmVNYW5pZmVzdKNnZmFpbHVyZYBnc3VjY2Vzc4miZGNvZGV4GXNpZ25pbmdDcmVkZW50aWFsLnRydXN0ZWRjdXJseE1zZWxmI2p1bWJmPS9jMnBhL3VybjpjMnBhOjQ3MmY5Y2ZhLWExZDEtYjY3My0xMDU1LTRjYjdhNjFkYmEwYy9jMnBhLnNpZ25hdHVyZaJkY29kZXgdY2xhaW1TaWduYXR1cmUuaW5zaWRlVmFsaWRpdHljdXJseE1zZWxmI2p1bWJmPS9jMnBhL3VybjpjMnBhOjQ3MmY5Y2ZhLWExZDEtYjY3My0xMDU1LTRjYjdhNjFkYmEwYy9jMnBhLnNpZ25hdHVyZaJkY29kZXgYY2xhaW1TaWduYXR1cmUudmFsaWRhdGVkY3VybHhNc2VsZiNqdW1iZj0vYzJwYS91cm46YzJwYTo0NzJmOWNmYS1hMWQxLWI2NzMtMTA1NS00Y2I3YTYxZGJhMGMvYzJwYS5zaWduYXR1cmWiZGNvZGV4GWFzc2VydGlvbi5oYXNoZWRVUkkubWF0Y2hjdXJseGFzZWxmI2p1bWJmPS9jMnBhL3VybjpjMnBhOjQ3MmY5Y2ZhLWExZDEtYjY3My0xMDU1LTRjYjdhNjFkYmEwYy9jMnBhLmFzc2VydGlvbnMvYzJwYS5pbmdyZWRpZW50LnYzomRjb2RleBlhc3NlcnRpb24uaGFzaGVkVVJJLm1hdGNoY3VybHhkc2VsZiNqdW1iZj0vYzJwYS91cm46YzJwYTo0NzJmOWNmYS1hMWQxLWI2NzMtMTA1NS00Y2I3YTYxZGJhMGMvYzJwYS5hc3NlcnRpb25zL2MycGEuaW5ncmVkaWVudC52M19fMaJkY29kZXgZYXNzZXJ0aW9uLmhhc2hlZFVSSS5tYXRjaGN1cmx4XnNlbGYjanVtYmY9L2MycGEvdXJuOmMycGE6NDcyZjljZmEtYTFkMS1iNjczLTEwNTUtNGNiN2E2MWRiYTBjL2MycGEuYXNzZXJ0aW9ucy9jMnBhLmFjdGlvbnMudjKiZGNvZGV4GWFzc2VydGlvbi5oYXNoZWRVUkkubWF0Y2hjdXJseF1zZWxmI2p1bWJmPS9jMnBhL3VybjpjMnBhOjQ3MmY5Y2ZhLWExZDEtYjY3My0xMDU1LTRjYjdhNjFkYmEwYy9jMnBhLmFzc2VydGlvbnMvYzJwYS5oYXNoLmRhdGGiZGNvZGV4GWFzc2VydGlvbi5oYXNoZWRVUkkubWF0Y2hjdXJseHtzZWxmI2p1bWJmPS9jMnBhL3VybjpjMnBhOjQ3MmY5Y2ZhLWExZDEtYjY3My0xMDU1LTRjYjdhNjFkYmEwYy9jMnBhLmFzc2VydGlvbnMvY29tLm1ldGEuZ2VuZXJhdGVkLW1lZGlhLXByb3ZlbmFuY2UubWV0YWRhdGGiZGNvZGV4GGFzc2VydGlvbi5kYXRhSGFzaC5tYXRjaGN1cmx4XXNlbGYjanVtYmY9L2MycGEvdXJuOmMycGE6NDcyZjljZmEtYTFkMS1iNjczLTEwNTUtNGNiN2E2MWRiYTBjL2MycGEuYXNzZXJ0aW9ucy9jMnBhLmhhc2guZGF0YW1pbmZvcm1hdGlvbmFsgqJkY29kZXgec2lnbmluZ0NyZWRlbnRpYWwub2NzcC5za2lwcGVkY3VybHhNc2VsZiNqdW1iZj0vYzJwYS91cm46YzJwYTo0NzJmOWNmYS1hMWQxLWI2NzMtMTA1NS00Y2I3YTYxZGJhMGMvYzJwYS5zaWduYXR1cmWiZGNvZGV4HGluZ3JlZGllbnQudW5rbm93blByb3ZlbmFuY2VjdXJseGFzZWxmI2p1bWJmPS9jMnBhL3VybjpjMnBhOjQ3MmY5Y2ZhLWExZDEtYjY3My0xMDU1LTRjYjdhNjFkYmEwYy9jMnBhLmFzc2VydGlvbnMvYzJwYS5pbmdyZWRpZW50LnYzbmFjdGl2ZU1hbmlmZXN0omN1cmx4PnNlbGYjanVtYmY9L2MycGEvdXJuOmMycGE6NDcyZjljZmEtYTFkMS1iNjczLTEwNTUtNGNiN2E2MWRiYTBjZGhhc2hYIDaJ21yVrQO8dNlr5A1gnq2lY3VC0gf7Z8RpIqugX9/PbmNsYWltU2lnbmF0dXJlomN1cmx4TXNlbGYjanVtYmY9L2MycGEvdXJuOmMycGE6NDcyZjljZmEtYTFkMS1iNjczLTEwNTUtNGNiN2E2MWRiYTBjL2MycGEuc2lnbmF0dXJlZGhhc2hYIBpeqEQupLGVdD8OYcFhAfjJw4PFh2lTWcT53niO3ZPf"
WELCOME_SVG = ('<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" '
               'width="1600" height="600" viewBox="0 0 1600 600"><image width="1600" height="600" '
               'preserveAspectRatio="xMidYMid meet" href="data:image/webp;base64,' + WELCOME_ART_B64 + '"/></svg>').encode()
WELCOME_IMG = b'<img src="/images/cfm/welcome.svg" class="oobe-illustration" id="kibaWelcomeImage" aria-hidden="true">'
import re
WELCOME_BLOCK = re.compile(rb'<iron-icon id="welcomeAnimationFirstFrame".*?</oobe-cr-lottie>', re.S)
art_done = {"html": 0, "svg": 0}

def welcome_art(raw):
    # /images/cfm/welcome.svg: the 664x355 video-call illustration (replaced by the full KibaOS banner). (Not <svg id="welcomeSvg">,
    # which belongs to the graduation app.)
    if raw.startswith(b'<svg version="1.1" id="Layer_1"') and b'viewBox="0 0 664 355"' in raw[:700]:
        art_done["svg"] += 1
        return WELCOME_SVG
    if b'id="welcomeAnimationFirstFrame"' in raw and b'welcome_screen_animation.json' in raw:
        new, n = WELCOME_BLOCK.subn(WELCOME_IMG, raw)
        if n:
            art_done["html"] += 1
            return new
    return raw

def unpack_entry(p):
    if p[:2] == b"\x1f\x8b":
        return "gzip", gzip.decompress(p)
    if p[:2] == BROTLI_MAGIC:
        if brotli is None:
            raise RuntimeError("brotli entry but python brotli module missing")
        size = int.from_bytes(p[2:8], "little")
        raw = brotli.decompress(p[8:])
        if len(raw) != size:
            raise RuntimeError("brotli size mismatch")
        return "brotli", raw
    return None, p

def pack_entry(kind, raw):
    if kind == "gzip":
        return gzip.compress(raw, 9, mtime=0)
    if kind == "brotli":
        return BROTLI_MAGIC + len(raw).to_bytes(6, "little") + brotli.compress(raw)
    return raw

def do_pak(path):
    d = open(path, "rb").read()
    # Locale paks (locales/*.pak) are gzip-compressed as a WHOLE FILE around a
    # normal pak; unwrap, rewrite the inner pak, and gzip it back.
    if d[:2] == b"\x1f\x8b":
        return do_pak_bytes(path, gzip.decompress(d), True)
    return do_pak_bytes(path, d, False)

def do_pak_bytes(path, d, wrapped):
    if len(d) < 12 or struct.unpack_from("<I", d, 0)[0] != 5:
        stats["skipped"].append(path + " (not pak v5)")
        return False
    enc = d[4]
    count, acount = struct.unpack_from("<HH", d, 8)
    ents = [struct.unpack_from("<HI", d, 12 + i * 6) for i in range(count + 1)]
    abase = 12 + (count + 1) * 6
    aliases = d[abase:abase + acount * 4]
    payloads, changed = [], 0
    for i in range(count):
        p = d[ents[i][1]:ents[i + 1][1]]
        try:
            kind, raw = unpack_entry(p)
        except Exception as e:
            stats["skipped"].append("%s entry %d: %s" % (path, ents[i][0], e))
            payloads.append(p)
            continue
        raw2 = welcome_art(raw)
        new, ch = swap(raw2, True)
        if in_aura(path) and is_text_blob(new) and has_extra(new):
            new2 = swap_extra(new, False, path)
            ch = ch or new2 != new
            new = new2
        ch = ch or raw2 is not raw
        if ch:
            p = pack_entry(kind, new)
            changed += 1
        payloads.append(p)
    if not changed:
        return False
    # rebuild
    head = d[:8] + struct.pack("<HH", count, acount)
    off = 12 + (count + 1) * 6 + acount * 4
    table, body = b"", b""
    for i in range(count):
        table += struct.pack("<HI", ents[i][0], off + len(body))
        body += payloads[i]
    table += struct.pack("<HI", ents[count][0], off + len(body))
    out = head + table + aliases + body
    # verify: same ids, same alias table, same count
    c2, a2 = struct.unpack_from("<HH", out, 8)
    e2 = [struct.unpack_from("<HI", out, 12 + i * 6) for i in range(c2 + 1)]
    assert (c2, a2) == (count, acount)
    assert [x[0] for x in e2] == [x[0] for x in ents]
    assert out[abase:abase + acount * 4] == aliases
    tmp = path + ".kiba-tmp"
    open(tmp, "wb").write(gzip.compress(out, 9, mtime=0) if wrapped else out)
    os.chmod(tmp, os.stat(path).st_mode)
    os.replace(tmp, path)
    stats["paks"] += 1
    stats["entries"] += changed
    return True

def do_file(path):
    # never touch signed/keyed material: a changed byte breaks the signature
    if "keyring" in path or "gnupg" in path or path.endswith((".gpg", ".sig", ".asc", ".kbx", ".key", ".pem")):
        return
    try:
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path) > 2 * 1024 ** 3:
            return
        d = open(path, "rb").read()
    except OSError:
        return
    extra = in_aura(path) and has_extra(d)
    if b"AuraDE" not in d and "AuraDE".encode("utf-16-le") not in d and not extra and \
       not any(t.encode() in d or t.encode("utf-16-le") in d for t in TAGLINES_OLD):
        if not path.endswith(".pak"):
            return
    if path.endswith(".pak"):
        do_pak(path)
        return
    is_elf = d.startswith(b"\x7fELF")
    is_text = b"\x00" not in d[:8192] and not is_elf
    new, ch = swap(d, is_text)
    if extra and (is_text or is_elf):
        new = swap_extra(new, is_elf, path)
        ch = new != d
    if ch:
        mode = os.stat(path).st_mode
        open(path, "wb").write(new)
        os.chmod(path, mode)
        stats["files"] += 1

def pak_entries(path):
    d = open(path, "rb").read()
    if d[:2] == b"\x1f\x8b":
        d = gzip.decompress(d)
    if len(d) < 12 or struct.unpack_from("<I", d, 0)[0] != 5:
        return
    count = struct.unpack_from("<H", d, 8)[0]
    ents = [struct.unpack_from("<HI", d, 12 + i * 6) for i in range(count + 1)]
    for i in range(count):
        p = d[ents[i][1]:ents[i + 1][1]]
        try:
            p = unpack_entry(p)[1]
        except Exception:
            continue
        yield ents[i][0], p

def verify(roots):
    """Fail the build if the welcome title could still say AuraDE."""
    bad = []
    for root in roots:
        for dp, dn, fn in os.walk(root):
            for f in fn:
                path = os.path.join(dp, f)
                if f.endswith(".pak") and not os.path.islink(path):
                    for i, p in pak_entries(path):
                        if b"AuraDE" in p or "AuraDE".encode("utf-16-le") in p:
                            bad.append("%s entry %d" % (path, i))
    en = [r for r in roots if os.path.isdir(r)]
    found_locale = any(os.path.exists(os.path.join(r, "locales", "en-US.pak")) for r in en)
    print("kiba-rebrand: verify: %d pak entr(ies) still contain AuraDE; en-US locale pak %s"
          % (len(bad), "present" if found_locale else "NOT FOUND"))
    for b in bad[:20]:
        print("kiba-rebrand: STILL AuraDE: " + b, file=sys.stderr)
    return not bad and found_locale

def main(roots):
    for root in roots:
        for dp, dn, fn in os.walk(root):
            for f in fn:
                do_file(os.path.join(dp, f))
    print("kiba-rebrand: welcome art: page=%(html)d svg=%(svg)d" % art_done)
    print("kiba-rebrand: %(paks)d pak(s) / %(entries)d pak entries / %(files)d file(s) rewritten" % stats)
    print("kiba-rebrand: %d ELF string(s) patched in place (NUL-padded)" % stats["elf_patched"])
    for (pth, term), c in sorted(stats["elf_too_long"].items()):
        print("kiba-rebrand: NOTE %s: %d x \"%s\" not patched in the binary (KibaOS is longer; "
              "same-length only)" % (pth, c, term), file=sys.stderr)
    for s in stats["skipped"]:
        print("kiba-rebrand: SKIPPED " + s, file=sys.stderr)
    if not verify(roots):
        sys.exit(2)

if __name__ == "__main__":
    main(sys.argv[1:] or ["/usr/lib/chromiumos-ash", "/usr/lib/kibaos-greeter", "/usr/share"])
KIBAREBRAND

    chmod +x "$dest"
}

stage_rebrand() {
    local root="$ISO_AIROOTFS"

    log "Staging KibaOS rebrand"

    write_rebrand_tool "${root}/usr/local/bin/kiba-rebrand"

    # Keep the tool and re-run it whenever pacman reinstalls/updates the
    # AuraDE packages -- otherwise an update restores "AuraDE".
    mkdir -p "${root}/etc/pacman.d/hooks"

    cat >"${root}/etc/pacman.d/hooks/99-kibaos-rebrand.hook" <<'KIBAHOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = chromiumos-ash
Target = kibaos-greeter

[Action]
Description = Rebranding AuraDE -> KibaOS...
When = PostTransaction
Exec = /usr/bin/python3 /usr/local/bin/kiba-rebrand /usr/lib/chromiumos-ash /usr/lib/kibaos-greeter
KIBAHOOK

    cat >"${root}/root/kibaos-customize.d/20-rebrand.sh" <<'REBRANDRUN'
#!/usr/bin/env bash
set -euo pipefail

[ -x /usr/lib/chromiumos-ash/chrome ] || {
    echo "ERROR: chromiumos-ash is not installed in the image; nothing to rebrand" >&2
    exit 1
}

python3 /usr/local/bin/kiba-rebrand /usr/lib/chromiumos-ash /usr/lib/kibaos-greeter /usr/share /opt ||
    { echo "ERROR: kiba-rebrand failed" >&2; exit 1; }

# Verify: no display-case name left in ASCII or UTF-16, anywhere that ships
_left="$(grep -rlaE 'AuraDE|A.u.r.a.D.E|Fast\. Secure\. Effortless' /usr/lib/chromiumos-ash /usr/lib/kibaos-greeter /usr/share /opt 2>/dev/null | grep -v '\.pak$' || true)"
[ -n "$_left" ] && echo "!! rebrand: display-name strings still present in: $_left" >&2
exit 0
REBRANDRUN
}

# Boot animation (KibaLabsLLC/Assets Splash/install.sh), copied from build_4.sh.
stage_boot_animation() {
    log "Staging KibaOS boot animation"

    cat >"${ISO_AIROOTFS}/root/kibaos-customize.d/30-boot-animation.sh" <<'KIBABOOTANIM'
#!/usr/bin/env bash
set -euo pipefail
KIBA_PLYMOUTH_DIR="/usr/share/plymouth/themes/kibaos"
KIBA_SPLASH_SRC="/tmp/kiba-assets-splash"

mkdir -p /usr/share/kibaos

rm -rf "$KIBA_SPLASH_SRC"
_splash_ok=0
for _try in 1 2 3 4 5;do
    if git clone --depth 1 https://github.com/KibaLabsLLC/Assets "$KIBA_SPLASH_SRC"&&[ -f "$KIBA_SPLASH_SRC/Splash/install.sh" ];then
        _splash_ok=1
        break
    fi
    echo "!! Assets clone attempt $_try/5 failed -- retrying in 5s" >&2
    rm -rf "$KIBA_SPLASH_SRC"
    sleep 5
done
[ "$_splash_ok" -eq 1 ]||{
    echo "ERROR: could not fetch KibaLabsLLC/Assets (Splash/install.sh)" >&2
    exit 1
}

mkdir -p /etc/plymouth
cat >/etc/plymouth/plymouthd.conf <<'PLYMOUTHD'
[Daemon]
Theme=kibaos
ShowDelay=0
DeviceTimeout=8
PLYMOUTHD

chmod +x "$KIBA_SPLASH_SRC/Splash/install.sh"
(cd "$KIBA_SPLASH_SRC/Splash"&&./install.sh)||echo "!! Splash install.sh reported a failure (usually the initramfs rebuild) -- checking theme files anyway" >&2

for _f in kibaos.plymouth kibaos.script background.png logo.png raccoon.png;do
    [ -s "$KIBA_PLYMOUTH_DIR/$_f" ]||{
        echo "ERROR: Splash asset $_f was not installed into $KIBA_PLYMOUTH_DIR" >&2
        exit 1
    }
done
echo "=== Boot splash: KibaLabsLLC/Assets Splash installed via install.sh ==="

magick "$KIBA_PLYMOUTH_DIR/logo.png" -filter Lanczos -resize '480x480>' /usr/share/kibaos/plymouth-logo.png||cp "$KIBA_PLYMOUTH_DIR/logo.png" /usr/share/kibaos/plymouth-logo.png
cp /usr/share/kibaos/plymouth-logo.png /usr/share/plymouth/arch-logo.png
for _theme_dir in bgrt spinner;do
    if [ -d "/usr/share/plymouth/themes/$_theme_dir" ];then
        cp /usr/share/kibaos/plymouth-logo.png "/usr/share/plymouth/themes/$_theme_dir/watermark.png"
    fi
done

plymouth-set-default-theme -R kibaos||echo "!! plymouth-set-default-theme -R failed" >&2
[ "$(plymouth-set-default-theme)" = "kibaos" ]||{
    echo "ERROR: default Plymouth theme is not kibaos" >&2
    exit 1
}

rm -rf "$KIBA_SPLASH_SRC"
echo "=== Boot animation: kibaos theme applied ==="
KIBABOOTANIM
}

# Special login session (copied from build_4.sh): greetd config with the
# kibaos-greeter + supervised KibaDE/Ash session, live-user autologin, wait-for-
# DRM and GPU-select units, greeter state dirs, and the wayland Ozone platform
# Ash uses as a client of labwc.
stage_login_session() {
    log "Staging KibaOS login session"

    cat >"${ISO_AIROOTFS}/root/kibaos-customize.d/40-login-session.sh" <<'KIBALOGINSESSION'
#!/usr/bin/env bash
set -euo pipefail

mkdir -p /usr/share/wayland-sessions
rm -rf /usr/share/wayland-sessions/budgie-desktop.desktop

# Ash runs as a Wayland client inside labwc: it must use the wayland Ozone
# platform. Do not rewrite the launchers to x11 or drm.
echo "=== Ash launch flags mentioning ozone/DISPLAY (check these) ===" >&2
cat >/usr/local/bin/kibaos-greetd-config <<'GREETDCFGSCRIPT'
#!/bin/bash
set -e
_user="${1:-}"
mkdir -p /etc/greetd
_tmp="$(mktemp /etc/greetd/.kibaos.toml.XXXXXX)"
{
printf '[terminal]\nvt = 1\n\n'
printf '[default_session]\n'
printf 'command = "/usr/lib/kibaos-greeter/kibaos-greeter-session"\n'
printf 'user = "greeter"\n'
if [ -n "$_user" ];then
_cmd="/usr/bin/kibaos-session-supervisor /usr/bin/chromiumos-ash-session"
printf '\n[initial_session]\ncommand = "%s"\nuser = "%s"\n' "$_cmd" "$_user"
fi
} >"$_tmp"
chmod 644 "$_tmp"
mv -f "$_tmp" /etc/greetd/kibaos.toml
GREETDCFGSCRIPT
chmod 755 /usr/local/bin/kibaos-greetd-config
/usr/local/bin/kibaos-greetd-config
mkdir -p /var/lib/AccountsService/users
cat >/var/lib/AccountsService/users/liveuser <<'LIVEUSERACCOUNTS'
[User]
Session=chromiumos-ash
XSession=chromiumos-ash
SystemAccount=false
LIVEUSERACCOUNTS
chmod 600 /var/lib/AccountsService/users/liveuser
chown root:root /var/lib/AccountsService/users/liveuser
grep -qx '/bin/bash' /etc/shells||echo '/bin/bash' >>/etc/shells
if [ -f /etc/pam.d/greetd ]&&[ -e /usr/lib/security/pam_gnome_keyring.so ]&&! grep -q pam_gnome_keyring /etc/pam.d/greetd;then
echo 'auth       optional     pam_gnome_keyring.so' >>/etc/pam.d/greetd
echo 'session    optional     pam_gnome_keyring.so auto_start' >>/etc/pam.d/greetd
fi
passwd -u liveuser 2>/dev/null||true
chage -I -1 -m 0 -M 99999 -E -1 liveuser 2>/dev/null||true
cat >/usr/local/bin/kibaos-live-autologin <<'LIVEAUTOLOGIN'
#!/bin/bash
[ -d /run/archiso ]||exit 0
id liveuser >/dev/null 2>&1||exit 0
if ! grep -qs '^user = "liveuser"' /etc/greetd/kibaos.toml;then
/usr/local/bin/kibaos-greetd-config liveuser
logger -t kibaos-live-autologin "greetd config was missing autologin; rewrote it"
fi
rm -f /run/greetd.run
mkdir -p /var/lib/AccountsService/users
if ! grep -qs '^Session=chromiumos-ash' /var/lib/AccountsService/users/liveuser;then
printf '[User]\nSession=chromiumos-ash\nXSession=chromiumos-ash\nSystemAccount=false\n' >/var/lib/AccountsService/users/liveuser
chmod 600 /var/lib/AccountsService/users/liveuser
fi
passwd -u liveuser >/dev/null 2>&1||true
exit 0
LIVEAUTOLOGIN
chmod +x /usr/local/bin/kibaos-live-autologin
cat >/etc/systemd/system/kibaos-live-autologin.service <<'LIVEAUTOLOGINSVC'
[Unit]
Description=Ensure greetd autologin for the KibaOS live user
Before=kibaos-greetd.service display-manager.service
After=local-fs.target systemd-sysusers.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/kibaos-live-autologin

[Install]
WantedBy=graphical.target
LIVEAUTOLOGINSVC
systemctl enable kibaos-live-autologin.service
cat >/usr/local/bin/kibaos-wait-drm <<'WAITDRM'
#!/bin/bash
for _ in $(seq 1 40);do
for c in /sys/class/drm/card[0-9]*;do
[ -e "$c/device/driver" ]||continue
drv="$(basename "$(readlink -f "$c/device/driver")")"
case "$drv" in
simpledrm|simple-framebuffer|simplefb|efifb|vesafb);;
*)exit 0
esac
done
sleep 0.5
done
logger -t kibaos-wait-drm "no non-simpledrm GPU driver after 20s, starting greetd anyway"
exit 0
WAITDRM
chmod +x /usr/local/bin/kibaos-wait-drm
mkdir -p /etc/systemd/system/kibaos-greetd.service.d
cat >/etc/systemd/system/kibaos-greetd.service.d/10-kibaos-wait-drm.conf <<'GDMWAITDRM'
[Service]
ExecStartPre=/usr/local/bin/kibaos-wait-drm
TimeoutStartSec=90
GDMWAITDRM
cat >/usr/local/bin/kibaos-gpu-select <<'GPUSELECT'
#!/bin/bash
for d in /sys/bus/pci/devices/*;do
[ "$(cat "$d/vendor" 2>/dev/null)" = "0x10de" ]||continue
case "$(cat "$d/class" 2>/dev/null)" in 0x0300*|0x0302*);;*)continue;esac
id=$(($(cat "$d/device")))
if [ "$id" -lt $((0x1e00)) ];then
logger -t kibaos-gpu-select "pre-Turing NVIDIA GPU $(cat "$d/device"): using nouveau"
modprobe nouveau||true
exit 0
fi
done
exit 0
GPUSELECT
chmod +x /usr/local/bin/kibaos-gpu-select
cat >/etc/systemd/system/kibaos-gpu-select.service <<'GPUSELECTSVC'
[Unit]
Description=Use nouveau for NVIDIA GPUs the open kernel modules do not support
After=systemd-udev-trigger.service
Before=kibaos-greetd.service display-manager.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/kibaos-gpu-select

[Install]
WantedBy=graphical.target
GPUSELECTSVC
systemctl enable kibaos-gpu-select.service
for _f in /usr/share/wayland-sessions/chromiumos-ash.desktop /usr/bin/kibaos-session-supervisor /usr/lib/systemd/system/kibaos-greetd.service /usr/lib/kibaos-greeter/kibaos-greeter-session /usr/bin/labwc;do
[ -e "$_f" ]||{
echo "ERROR: autologin prerequisite missing: $_f" >&2
exit 1
}
done
id greeter >/dev/null 2>&1||echo "WARNING: greeter user missing at build time (created by sysusers at boot)" >&2
if [ ! -f /etc/pam.d/greetd ];then
printf '#%PAM-1.0\nauth       required     pam_securetty.so\nauth       requisite    pam_nologin.so\nauth       include      system-local-login\naccount    include      system-local-login\nsession    include      system-local-login\n' >/etc/pam.d/greetd
fi
mkdir -p /var/lib/kibaos-greeter /var/cache/kibaos-greeter
chown greeter:greeter /var/lib/kibaos-greeter /var/cache/kibaos-greeter 2>/dev/null||true
KIBALOGINSESSION
}

stage_live_user() {
    log "Staging live user"

    cat >"${ISO_AIROOTFS}/root/kibaos-customize.d/15-live-user.sh" <<'LIVEUSER'
#!/usr/bin/env bash
set -euo pipefail

for g in users wheel audio video input network storage power;do
    groupadd -r "$g" 2>/dev/null||true
done

id liveuser >/dev/null 2>&1 ||
    useradd -m -u 1000 -s /bin/bash -c "KibaOS Live User" liveuser
for g in users wheel audio video input network storage power;do
    usermod -aG "$g" liveuser 2>/dev/null||true
done
echo "liveuser:live" | chpasswd

mkdir -p /etc/sudoers.d
echo 'liveuser ALL=(ALL) NOPASSWD: ALL' >/etc/sudoers.d/liveuser
chmod 0440 /etc/sudoers.d/liveuser

grep -qx '/bin/bash' /etc/shells || echo '/bin/bash' >>/etc/shells
chown -R 1000:1000 /home/liveuser
chmod 0777 /home /home/liveuser
LIVEUSER
}

stage_install_packages() {
    log "Staging KibaOS package install"

    install -d -m 0755 "${ISO_AIROOTFS}/etc/pacman.d" \
        "${ISO_AIROOTFS}/etc/kibaos-installer"
    install -Dm0644 "${KIBAOS_REPO_KEYRING}" \
        "${ISO_AIROOTFS}/etc/pacman.d/kibaos-core.gpg"
    printf '%s\n' "$KIBAOS_REPO_FINGERPRINT" \
        >"${ISO_AIROOTFS}/etc/kibaos-installer/repo-fingerprint"
    printf '%s\n' kibaos-core \
        >"${ISO_AIROOTFS}/etc/kibaos-installer/repo-name"

    cat >"${ISO_AIROOTFS}/root/kibaos-customize.d/05-install-packages.sh" <<'INSTALLPKGS'
#!/usr/bin/env bash
set -euo pipefail

cat >/etc/pacman.d/mirrorlist <<'MIRRORLIST'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
Server = https://america.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
MIRRORLIST

sed -i 's/^CheckSpace/#CheckSpace/' /etc/pacman.conf
pacman-key --init
pacman-key --populate archlinux

# The KibaOS packages carry signatures made after they were built. Trust the
# key that made them, require a good signature for every local file, and check
# each one before pacman sees it, so a package replaced on disk fails here
# instead of installing.
_fpr="$(cat /etc/kibaos-installer/repo-fingerprint)"
pacman-key --add /etc/pacman.d/kibaos-core.gpg
pacman-key --lsign-key "$_fpr"
if grep -qE '^[#[:space:]]*LocalFileSigLevel' /etc/pacman.conf; then
    sed -i -E 's/^[#[:space:]]*LocalFileSigLevel.*/LocalFileSigLevel = Required/' /etc/pacman.conf
else
    sed -i '/^\[options\]/a LocalFileSigLevel = Required' /etc/pacman.conf
fi

pacman -Syy --noconfirm
for _pkg in /root/kibaos-packages/*.pkg.tar.*; do
    case "$_pkg" in *.sig) continue ;; esac
    gpgv --keyring /etc/pacman.d/kibaos-core.gpg "$_pkg.sig" "$_pkg"
done
pacman -U --noconfirm --needed /root/kibaos-packages/*.pkg.tar.*

rm -rf /root/kibaos-packages
INSTALLPKGS
}

stage_cleanup() {
    cat >"${ISO_AIROOTFS}/root/kibaos-customize.d/90-cleanup.sh" <<'CLEANUP'
#!/usr/bin/env bash
set -euo pipefail

# Qt's own developer tools (Assistant, Designer, Linguist and QDBusViewer)
# arrive with qt6-tools, which the KDE theme integration pulls in. The package
# stays installed, but its menu entries are removed so they do not look like
# everyday KibaOS applications.
for _qt_package in qt6-tools qtcreator; do
    pacman -Q "$_qt_package" >/dev/null 2>&1 || continue
    while IFS= read -r _qt_entry; do
        case $_qt_entry in
            /usr/share/applications/*.desktop) rm -f -- "$_qt_entry" ;;
        esac
    done < <(pacman -Qlq "$_qt_package" 2>/dev/null)
done

# Remove visible menu entries whose displayed name or generic name says server,
# hardware, browser, utility or video capture. Helium is the one browser that
# stays. Comments and file names are not matched, so unrelated apps stay.
for _entry in /usr/share/applications/*.desktop; do
    [[ -f $_entry ]] || continue
    _base=${_entry##*/}
    case ${_base,,} in *helium*) continue ;; esac
    _type=$(awk -F= '/^\[/ { in_main = ($0 == "[Desktop Entry]"); next }
      in_main && $1 == "Type" { print $2; exit }' "$_entry")
    [[ -z $_type || $_type == Application ]] || continue
    _no_display=$(awk -F= '/^\[/ { in_main = ($0 == "[Desktop Entry]"); next }
      in_main && $1 == "NoDisplay" { print tolower($2); exit }' "$_entry")
    if [[ $_no_display == true ]]; then continue; fi
    _text=$(awk -F= '/^\[/ { in_main = ($0 == "[Desktop Entry]"); next }
      in_main && ($1 == "Name" || $1 == "GenericName") {
        sub(/^[^=]*=/, ""); print
      }' "$_entry")
    if printf '%s\n' "$_text" |
      grep -Eiq '(^|[^[:alnum:]])(server|hardware|browser|utility|utilities)([^[:alnum:]]|$)|video capture'; then
        rm -f -- "$_entry"
    fi
done

systemctl enable NetworkManager 2>/dev/null || true

# Never ship a pre-generated keyring; pacman-init.service creates one at boot.
rm -rf /etc/pacman.d/gnupg
pacman -Scc --noconfirm || true
rm -rf /var/cache/pacman/pkg/*
CLEANUP
}

# mkarchiso installs packages.x86_64 from the repositories the profile's
# pacman.conf names. A name no repository has stops the build there, hours in,
# as a pacman transaction error inside a log. Ask first, so the answer is the
# package name and why it is not there.
require_iso_packages() {
    local list=$1 package missing=()

    while IFS= read -r package; do
        pacman -Si -- "$package" >/dev/null 2>&1 || missing+=("$package")
    done <"$list"
    ((${#missing[@]} == 0)) ||
        die "No configured repository has ${missing[*]}, which the ISO package list names. An AUR package has to be built into a repository the image installs from before it can be listed here."
}

stage_iso_profile() {
    local arch_pkgs="${ISO_PROFILE}/packages.x86_64"

    log "Staging KibaOS ISO profile"

    rm -rf "$ISO_PROFILE"
    cp -r /usr/share/archiso/configs/releng/ "$ISO_PROFILE"
    mkdir -p "$ISO_AIROOTFS" "${ISO_AIROOTFS}/root/kibaos-customize.d"

    if [[ -f "${ISO_AIROOTFS}/usr/lib/initcpio/install/archiso" ]]; then
        sed -i '/11-dm-initramfs\.rules/d' \
            "${ISO_AIROOTFS}/usr/lib/initcpio/install/archiso"
    fi

    cat >"${ISO_PROFILE}/profiledef.sh" <<'PROFILEDEF'
#!/usr/bin/env bash
iso_name="kibaos"
iso_label="KIBAOS"
iso_publisher="Kiba Labs, LLC <https://kibaos.com>"
iso_application="KibaOS — A friendly OS"
iso_version="$(date +%Y.%m)"
install_dir="arch"
buildmodes=('iso')
bootmodes=('uefi.grub')
arch="x86_64"
pacman_conf="pacman.conf"
airootfs_image_type="squashfs"
airootfs_image_tool_options=('-comp' 'xz' '-Xbcj' 'x86' '-b' '1048576' '-Xdict-size' '1048576' '-no-duplicates' '-noappend')
file_permissions=(
["/etc/shadow"]="0:0:400"
["/etc/gshadow"]="0:0:400"
["/root"]="0:0:750"
["/home/liveuser"]="1000:1000:777")
PROFILEDEF
    chmod +x "${ISO_PROFILE}/profiledef.sh"

    # Minimal rootfs: the base system, kernel, firmware and archiso/plymouth
    # initramfs pieces ...
    cat >"$arch_pkgs" <<'MINIMALPKGS'
base
linux
linux-firmware
amd-ucode
intel-ucode
mkinitcpio
mkinitcpio-archiso
archlinux-keyring
dosfstools
mtools
sudo
bash
python
python-brotli
plymouth
git
imagemagick
greetd
labwc
xorg-xwayland
networkmanager
# --- GPU drivers / firmware ---
mesa
vulkan-radeon
vulkan-intel
vulkan-nouveau
intel-media-driver
libva-intel-driver
libva-mesa-driver
linux-firmware
linux-firmware-amd
linux-firmware-amdgpu
linux-firmware-atheros
linux-firmware-broadcom
linux-firmware-cirrus
linux-firmware-intel
linux-firmware-mediatek
linux-firmware-nvidia
linux-firmware-other
linux-firmware-radeon
linux-firmware-realtek
linux-firmware-ti
linux-firmware-liquidio
linux-firmware-marvell
linux-firmware-mellanox
linux-firmware-nfp
linux-firmware-qcom
linux-firmware-qlogic
egl-wayland
libva-nvidia-driver
nvidia-open
nvidia-utils
egl-wayland
libva-nvidia-driver
MINIMALPKGS

    # Drop blank/comment lines and duplicates. KibaOS packages are not listed
    # here: they are installed from local files in the 05-install-packages stage.
    grep -vE '^[[:space:]]*(#|$)' "$arch_pkgs" | LC_ALL=C sort -u >"${arch_pkgs}.tmp"
    mv "${arch_pkgs}.tmp" "$arch_pkgs"
    require_iso_packages "$arch_pkgs"

    collect_kibaos_packages "${ISO_AIROOTFS}/root/kibaos-packages"

    mkdir -p "${ISO_AIROOTFS}/etc/mkinitcpio.conf.d" "${ISO_AIROOTFS}/etc/mkinitcpio.d"

    cat >"${ISO_AIROOTFS}/etc/mkinitcpio.conf.d/archiso.conf" <<'INITRAMFS'
HOOKS=(base udev kms plymouth keyboard keymap modconf memdisk archiso block filesystems)
COMPRESSION="gzip"
INITRAMFS

    cat >"${ISO_AIROOTFS}/etc/mkinitcpio.d/linux.preset" <<'PRESET'
PRESETS=('archiso')
ALL_kver='/boot/vmlinuz-linux'
archiso_config='/etc/mkinitcpio.conf.d/archiso.conf'
archiso_image='/boot/initramfs-linux.img'
PRESET

    rm -rf "${ISO_PROFILE}/syslinux" "${ISO_PROFILE}/efiboot"
    mkdir -p "${ISO_PROFILE}/grub"

    cat >"${ISO_PROFILE}/grub/grub.cfg" <<'GRUBCFG'
set default=0
set timeout=0
insmod all_video
insmod gfxterm
terminal_output gfxterm

search --no-floppy --set=root --label %ARCHISO_LABEL%

menuentry "KibaOS" --class kibaos {
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux archisobasedir=%INSTALL_DIR% archisolabel=%ARCHISO_LABEL% cow_spacesize=4G quiet splash loglevel=3 rd.udev.log_level=3 vt.global_cursor_default=0 plymouth.use-simpledrm=1 selinux=0 drm.panic_screen=qr_code
    initrd /%INSTALL_DIR%/boot/intel-ucode.img /%INSTALL_DIR%/boot/amd-ucode.img /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux.img
}

menuentry "KibaOS (safe mode)" --class kibaos {
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux archisobasedir=%INSTALL_DIR% archisolabel=%ARCHISO_LABEL% cow_spacesize=4G systemd.unit=multi-user.target systemd.log_level=info selinux=0 drm.panic_screen=qr_code
    initrd /%INSTALL_DIR%/boot/intel-ucode.img /%INSTALL_DIR%/boot/amd-ucode.img /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux.img
}

menuentry 'UEFI Firmware Settings' --id 'uefi-firmware' {
    fwsetup
}
GRUBCFG

    # pacman.conf for the build: stock releng, no custom repo.
    local conf="${ISO_PROFILE}/pacman.conf"

    sed -i 's/^CheckSpace/#CheckSpace/' "$conf"
    sed -i 's/^#ParallelDownloads = 5/ParallelDownloads = 10/' "$conf"

    # Boot into the KibaOS greeter session.
    local wants="${ISO_AIROOTFS}/etc/systemd/system"

    mkdir -p "${wants}/default.target.wants" "${wants}/multi-user.target.wants"
    ln -sf /usr/lib/systemd/system/graphical.target "${wants}/default.target"
    ln -sf /usr/lib/systemd/system/kibaos-greetd.service "${wants}/display-manager.service"
    ln -sf /usr/lib/systemd/system/pacman-init.service "${wants}/multi-user.target.wants/pacman-init.service"
    ln -sf /usr/lib/systemd/system/NetworkManager.service "${wants}/multi-user.target.wants/NetworkManager.service"

    brand_airootfs
    stage_install_packages
    stage_live_user
    stage_rebrand
    stage_boot_animation
    stage_login_session
    stage_cleanup

    cat >"${ISO_AIROOTFS}/root/customize_airootfs.sh" <<'CUSTOMIZE'
#!/usr/bin/env bash
set -e
export GVFS_DISABLE_FUSE=1

rm -f /etc/machine-id
touch /etc/machine-id
systemd-machine-id-setup
systemd-sysusers || true

sed -i 's/#en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' >/etc/locale.conf
echo 'kibaos' >/etc/hostname

for _s in /root/kibaos-customize.d/*.sh;do
    echo "=== customize: ${_s##*/} ==="
    bash "$_s"
done
rm -rf /root/kibaos-customize.d

rm -f /etc/machine-id
touch /etc/machine-id
echo "=== customize_airootfs.sh complete ==="
CUSTOMIZE
    chmod +x "${ISO_AIROOTFS}/root/customize_airootfs.sh"
}

build_iso() {
    require_root

    local f

    rm -rf "$ISO_WORK" "$ISO_OUT"
    mkdir -p "$ISO_WORK" "$ISO_OUT"

    stage_iso_profile

    log "Running mkarchiso"

    mkarchiso -v -w "$ISO_WORK" -o "$ISO_OUT" "$ISO_PROFILE/"

    # Same UEFI repack as build_4.sh.
    cd "$WORKDIR"
    rm -rf iso_root
    mv "${ISO_WORK}/iso" iso_root
    rm -f "${ISO_OUT}"/*.iso

    for f in iso_root/EFI/BOOT/BOOTx64.EFI "${ISO_WORK}/efiboot.img"; do
        [[ -f "$f" ]] ||
            die "$f is missing -- cannot build the UEFI ISO"
    done

    cp -f "${ISO_WORK}/efiboot.img" iso_root/EFI/BOOT/efiboot.img

    xorriso -as mkisofs -iso-level 3 -full-iso9660-filenames -volid KIBAOS \
        -e EFI/BOOT/efiboot.img -no-emul-boot \
        -efi-boot-part --efi-boot-image \
        -o "$ISO_FILE" iso_root/

    [[ -f "$ISO_FILE" ]] ||
        die "kibaos.iso not found after xorriso!"

    rm -rf iso_root
}

# Same finish as build_4.sh: rename to kibaos-v$RUN_NUM.iso, dump the El Torito
# report, then sign the finished image. The signature is made over the file
# that will be published, by the key that never entered the compile stage, and
# it is checked against the public half before this returns.
finish_iso() {
    local dest_dir iso

    log "Finishing ISO"

    [[ -f "$ISO_FILE" ]] ||
        die "ISO missing: $ISO_FILE"
    [[ -n "${GPGKEY:-}" ]] ||
        die "No signing key: refusing to produce an unsigned ISO."

    dest_dir="$ISO_DEST"
    mkdir -p "$dest_dir" ||
        die "Cannot create ISO destination: $dest_dir"
    dest_dir="$(cd "$dest_dir" && pwd -P)"

    iso="${dest_dir}/${ISO_NAME}.iso"
    mv -f "$ISO_FILE" "$iso"

    xorriso -indev "$iso" \
        -report_el_torito plain -report_system_area plain 2>&1 |
        tail -n 60 || true

    log "Signing the ISO"
    bash "${CI_DIR}/sign-release-artifacts.sh" \
        --iso "$iso" \
        --key "$GPGKEY" \
        --keyring "$KIBAOS_REPO_KEYRING" ||
        die "Could not sign and verify the ISO."

    # The public half travels beside the image, so the signature can be checked
    # with nothing from this machine.
    install -m 0644 "$KIBAOS_REPO_KEYRING" "${dest_dir}/kibaos-release.gpg"

    # Every signature the build's own key made has now been exported. Never
    # leave a usable signing key behind in the work directory.
    if [[ "${KIBAOS_GENERATED_SIGNING_KEY:-0}" == "1" ]]; then
        log "Removing the build's ephemeral signing keyring"
        rm -rf -- "${KIBAOS_SIGNING_HOME:-/root/kibaos-signing}"
    fi

    printf 'ISO: %s\n' "$iso"
    printf 'Signature: %s.sig (key %s)\n' "$iso" "$GPGKEY"
    printf 'SHA256: %s.sha256\n' "$iso"
}

full_build() {
    require_root

    check_full_sources

    if (( NO_DEPS == 0 )); then
        install_host_dependencies
    fi

    check_full_dependencies

    generate_build_signing_key

    run_source_as_builder

    log "Bootstrapping isolated Arch build root"

    KIBAOS_WORKDIR="$WORKDIR" \
    ARCHROOT="$ARCHROOT" \
        bash "${CI_DIR}/bootstrap-arch-root.sh"

    log "Building KibaOS packages"
    # development: the repository build runs without signing material, because
    # makepkg and the PKGBUILDs are code and the key is not theirs to hold. It
    # is promoted to a signed release repository by the pass below.
    KIBAOS_WORKDIR="$WORKDIR" \
    ARCHROOT="$ARCHROOT" \
    REPO_DIR="$OUTPUT_REPO" \
    KIBAOS_RELEASE_CHANNEL=development \
        bash "${CI_DIR}/build-release-candidate.sh" --reuse-chromium

    log "Signing the kibaos-core package repository"
    local -a signing_dirs=()
    if compgen -G "${WORKDIR}/artifacts/*.pkg.tar.*" >/dev/null; then
        signing_dirs=(--sign-dir "${WORKDIR}/artifacts")
    fi
    bash "${CI_DIR}/sign-release-artifacts.sh" \
        --repo-dir "$OUTPUT_REPO" \
        "${signing_dirs[@]}" \
        --key "$GPGKEY" \
        --keyring "$KIBAOS_REPO_KEYRING" \
        --archive-out "$WORKDIR" ||
        die "Could not sign and verify the package repository."

    # The ISO is made after this in the release workflow, by
    # installer/build-iso.sh, from the repository signed above. That builder
    # writes the UEFI medium this project ships: a systemd-boot loader in an
    # EFI system partition Apple firmware starts, the kibaos.installer=
    # entries, and the live desktop. build_iso below stages a grub profile of
    # its own instead and writes an image with none of that, so
    # KIBAOS_SKIP_ISO=1 is what the workflow sets: exactly one ISO builder
    # runs there, and it is the gated one. Left unset, a local full build
    # still produces the grub image, which is what the code below is for.
    if [[ "${KIBAOS_SKIP_ISO:-0}" == "1" ]]; then
        log "Skipping the ISO build"
    else
        build_iso

        finish_iso
    fi

    printf 'Repository: %s\n' "$OUTPUT_REPO"

    echo "Build Complete!"
}

log "Starting KibaOS build"

if [[ "$SOURCE_STAGE" == "1" ]]; then
    # Unprivileged re-entry from run_source_as_builder.
    (( NO_DEPS == 1 )) ||
        die "Internal source stage requires --no-deps."

    build_source_packages
else
    full_build
fi
