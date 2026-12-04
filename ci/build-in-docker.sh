#!/usr/bin/env bash
# Run build-kibaos.sh in the image CI builds in, rebuilding that image only
# when what goes into it changes.
#
# ci/builder.Dockerfile installs ci/host-packages.txt on top of the pinned Arch
# base, so the toolchain is baked in rather than downloaded by every build.
# That only saves the download if the image itself survives: this script tags
# it with a digest of its three inputs (the Dockerfile, the package list and
# the base image), so an unchanged image is reused as-is and a changed input
# lands on a new tag instead of silently reusing a stale layer. The check is
# the tag, not the clock, so nothing rebuilds on a schedule.
#
# build-kibaos.sh still runs `pacman -Syu --needed` over the same list inside
# the image, which then fetches only what has moved since the image was made.
#
# Anything after the script name goes to build-kibaos.sh:
#
#   ci/build-in-docker.sh
#   ci/build-in-docker.sh --plan
#
# The run matches the workflow's: privileged, the repository at /w, the
# caller's uid as the build user, and the ccache directory at .build/ccache.
#
# Environment:
#   KIBAOS_ARCH_IMAGE     base image (default: the digest CI pins)
#   KIBAOS_BUILDER_IMAGE  image name to tag (default: kibaos-builder)
#   KIBAOS_DOCKER         docker or podman (default: docker)
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd -P)
# The same digest ci/run.sh's package job builds against, so a local build
# starts from the Arch base CI tests on and a re-upload under the tag cannot
# change what gets cached.
ARCH_IMAGE="${KIBAOS_ARCH_IMAGE:-docker.io/library/archlinux:base-devel@sha256:51dd3d24f7fba779e7c471caeee7804c50e8c134ad948e19685a1c83a42facc3}"
IMAGE_NAME="${KIBAOS_BUILDER_IMAGE:-kibaos-builder}"
ENGINE="${KIBAOS_DOCKER:-docker}"

die() {
    printf 'ci/build-in-docker.sh: %s\n' "$*" >&2
    exit 1
}

command -v "$ENGINE" >/dev/null 2>&1 ||
    die "the build needs $ENGINE; install it, or set KIBAOS_DOCKER to another engine"

dockerfile="${ROOT}/ci/builder.Dockerfile"
packages="${ROOT}/ci/host-packages.txt"
[[ -r $dockerfile ]] || die "missing ${dockerfile}"
[[ -r $packages ]] || die "missing ${packages}"

# The three inputs in a fixed order, hashed into the tag. A tag is cheap and
# readable; the digest is what makes "build it again?" answerable without
# asking the daemon what changed.
digest=$(
    {
        cat "$dockerfile"
        printf '%s\n' "-- arch image --" "$ARCH_IMAGE"
        cat "$packages"
    } | sha256sum | cut -c1-16
)
image="${IMAGE_NAME}:${digest}"

if "$ENGINE" image inspect "$image" >/dev/null 2>&1; then
    printf '==> Reusing builder image %s\n' "$image"
else
    printf '==> Building builder image %s\n' "$image"
    "$ENGINE" build \
        --build-arg "ARCH_IMAGE=${ARCH_IMAGE}" \
        --file "$dockerfile" \
        --tag "$image" \
        "${ROOT}/ci"
fi

# The build user takes the caller's uid so what lands in the mounted
# repository and the ccache directory is owned by whoever ran this, exactly as
# in the workflow. runuser keeps the caller's environment, so the source stage
# a non-root build user re-runs still sees KIBAOS_CCACHE_DIR and the rest.
exec "$ENGINE" run --rm --privileged \
    -v "${ROOT}:/w" \
    -e RUN_NUM="${RUN_NUM:-local}" \
    -e KIBA_ARCH="${KIBA_ARCH:-$(uname -m)}" \
    -e HOST_UID="$(id -u)" \
    -e KIBAOS_CCACHE_DIR=/w/.build/ccache \
    -e KIBAOS_CCACHE_MAX_SIZE="${KIBAOS_CCACHE_MAX_SIZE:-4G}" \
    "$image" \
    /bin/bash -c 'useradd -m -u "$HOST_UID" kibaos-builder && export KIBAOS_BUILD_USER=kibaos-builder && exec bash /w/build-kibaos.sh "$@"' \
    kibaos-build "$@"
