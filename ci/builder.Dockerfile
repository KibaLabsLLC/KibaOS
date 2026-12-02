# The image the "Build KibaOS" workflow builds in: the pinned Arch base with
# ci/host-packages.txt already installed, so a build does not download the
# whole toolchain again. build-kibaos.sh still runs `pacman -Syu --needed`
# over the same list, which only fetches what changed since this layer.
ARG ARCH_IMAGE
FROM ${ARCH_IMAGE}

COPY host-packages.txt /tmp/host-packages.txt
RUN grep -Ev '^[[:space:]]*(#|$)' /tmp/host-packages.txt \
      | xargs pacman -Syu --needed --noconfirm \
    && rm -rf /var/cache/pacman/pkg/* /tmp/host-packages.txt
