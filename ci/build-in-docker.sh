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
# A tag this machine does not have is first restored from the published
# repository, so a fresh clone, a new machine or a pruned daemon downloads an
# image that already exists instead of installing the whole toolchain again.
# Only a tag that is neither local nor published is built, which is exactly
# the case where one of the three inputs has changed. The workflow publishes
# the image it builds under the same tag, and a build here publishes its own,
# so the restore has something to find; a push this machine is not logged in
# for is a warning, because the build itself already finished.
#
# build-kibaos.sh still runs `pacman -Syu --needed` over the same list inside
# the image, which then fetches only what has moved since the image was made.
#
# Anything after the script name goes to build-kibaos.sh, except --print-tag:
#
#   ci/build-in-docker.sh
#   ci/build-in-docker.sh --plan
#   ci/build-in-docker.sh --print-tag   print the published tag for the
#                                       current inputs, the registry
#                                       reference the image and its cache live
#                                       under, and nothing else. That is how
#                                       the workflow names what it pushes
#                                       without keeping a second copy of the
#                                       hash. No engine is needed for it, but
#                                       a registry is: the flag is refused
#                                       without one.
#
# The run matches the workflow's: privileged, the repository at /w, the
# caller's uid as the build user, and the ccache directory at .build/ccache.
#
# Environment:
#   KIBAOS_ARCH_IMAGE     base image (default: the digest CI pins)
#   KIBAOS_BUILDER_IMAGE  image name to tag (default: kibaos-builder)
#   KIBAOS_BUILDER_REGISTRY
#                          published repository to restore the image from
#                          (default: ghcr.io/kibalabsllc/kibaos-builder; an
#                          empty value turns the restore off and builds every
#                          image this machine does not have)
#   KIBAOS_DOCKER         docker or podman (default: docker)
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd -P)
# The same digest ci/run.sh's package job builds against, so a local build
# starts from the Arch base CI tests on and a re-upload under the tag cannot
# change what gets cached.
ARCH_IMAGE="${KIBAOS_ARCH_IMAGE:-docker.io/library/archlinux:base-devel@sha256:51dd3d24f7fba779e7c471caeee7804c50e8c134ad948e19685a1c83a42facc3}"
IMAGE_NAME="${KIBAOS_BUILDER_IMAGE:-kibaos-builder}"
REGISTRY="${KIBAOS_BUILDER_REGISTRY-ghcr.io/kibalabsllc/kibaos-builder}"
ENGINE="${KIBAOS_DOCKER:-docker}"

die() {
    printf 'ci/build-in-docker.sh: %s\n' "$*" >&2
    exit 1
}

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

# The tag is printed before the engine is looked for, so the workflow can name
# the image it pushes on a machine that has the script but not an engine yet.
# It is the registry reference, not the local name: the image the workflow
# pushes, the cache beside it and a restore here are all addressed that way,
# and the bare local name would resolve to Docker Hub instead.
if [[ ${1:-} == --print-tag ]]; then
    [[ -n $REGISTRY ]] ||
        die '--print-tag prints the published tag; set KIBAOS_BUILDER_REGISTRY or drop the flag'
    printf '%s\n' "${REGISTRY}:${digest}"
    exit 0
fi

command -v "$ENGINE" >/dev/null 2>&1 ||
    die "the build needs $ENGINE; install it, or set KIBAOS_DOCKER to another engine"

if "$ENGINE" image inspect "$image" >/dev/null 2>&1; then
    printf '==> Reusing builder image %s\n' "$image"
# The pull is quiet because the usual miss is an image nobody has published
# yet, and the next line says what happened instead of the engine's error.
elif [[ -n $REGISTRY ]] &&
    "$ENGINE" pull "${REGISTRY}:${digest}" >/dev/null 2>&1; then
    "$ENGINE" tag "${REGISTRY}:${digest}" "$image"
    printf '==> Restored builder image %s from %s\n' "$image" "$REGISTRY"
else
    printf '==> Building builder image %s\n' "$image"
    # Tagged with the registry name as it is built, so the push below sends
    # the layers this run just made and the next machine can restore them.
    tag_args=(--tag "$image")
    [[ -n $REGISTRY ]] && tag_args+=(--tag "${REGISTRY}:${digest}")
    "$ENGINE" build \
        --build-arg "ARCH_IMAGE=${ARCH_IMAGE}" \
        --file "$dockerfile" \
        "${tag_args[@]}" \
        "${ROOT}/ci"

    # A push the caller is not logged in for is a warning, not a failed build:
    # the image is already on this machine, and the next build here reuses it
    # without asking the registry anything.
    if [[ -n $REGISTRY ]]; then
        if "$ENGINE" push "${REGISTRY}:${digest}" >/dev/null; then
            printf '==> Published builder image %s\n' "${REGISTRY}:${digest}"
        else
            printf '==> Could not publish %s; log in to push it, or the next machine builds it again\n' \
                "${REGISTRY}:${digest}" >&2
        fi
    fi
fi

# ccache writes each object under a temporary name beside the cache directory
# and renames it in, and creating that directory here keeps the first compile
# in a fresh clone from having to.
mkdir -p "${ROOT}/.build/ccache-tmp"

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
