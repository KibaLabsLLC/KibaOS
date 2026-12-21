# KibaOS CI tools

The scripts in this directory are small, inspectable gates rather than a
second build system. Run the cheap ones locally before starting a long build.

## The CI jobs

`ci/run.sh` is the one entry point. The GitHub workflow calls these jobs by
name and holds no checks of its own, so a local run does exactly what CI does:

~~~bash
ci/run.sh fast            # lint and gates, a few seconds
ci/run.sh installer 2/4   # one shard of the installer suite, or all of it
ci/run.sh fixtures        # ci/tests and the component tests
ci/run.sh packages        # build, check() and install the Arch packages (docker or podman)
ci/run.sh install-hooks   # run `ci/run.sh fast` before every git push
~~~

In `.github/workflows/source-integrity.yml` the integrity gate and the
installer suite run as two parallel jobs on every push to `main`, so a missing
directory or a stale package list fails a push instead of waiting for a hand-run
build. The slow release build (`build.yml`) still runs by hand. Actions are
pinned by major version, and the package job builds in an Arch container pinned
by digest, against the Arch archive snapshot in `pins/arch.snapshot`.

## Releases

`ci/release.sh` turns a built ISO and signed repository into a release:
`stage` checks every signature and writes the assets, SHA256SUMS and notes
from the CHANGELOG, `draft` tags the commit and uploads a draft release, and,
once a person has published it, `publish-repo` brings the hosted package
repository in line and reads it back. The workflow also runs
`publish-repo --repo` on every build, so the signed repository each build
produces reaches the `kibaos-core` release without a manual step. It never
publishes an ISO release itself. After that,
`aur` exports the AUR packages from the release tag and pushes them, a dry run
unless `AUR_SSH_KEY` names the AUR account's key.

A version that is already published keeps its published bytes. Rebuilding an
unchanged package still gives a different file (the build date is inside it),
and a database that describes the new file while the old one is still served
makes pacman refuse the download as corrupted. So the release repository is
built with `KIBAOS_PUBLISHED_REPO` pointing at a copy from
`ci/release.sh fetch-published`: `ci/reuse-published-packages.sh` swaps each
already published file back in, after checking its signature, and refuses if
the contents really changed without a new pkgrel.

`ci/release.sh check-repo` checks what is served the way pacman uses it: the
database is signed by the key in `pins/kibaos-release.gpg`, and every package
it names is uploaded with the checksum it records. CI runs it on every push to
main, weekly and on demand (the `hosted` job), outside `ci-ok`, since a change
can neither break nor fix what is already published.

## Source and package checks

~~~bash
ci/source-integrity-gate.sh
ci/public-release-leak-gate.sh
KIBAOS_VERIFY_CHROMIUMOS_ASH=0 ci/arch-package-smoke.sh
~~~

`verify-patch-series.sh` checks that the Lumen source the bootstrap checks
out and `patches/SERIES` describe the same tree. Every patch applies, or
`patches/STATUS` records it as carried (the tree already has the change) or
obsolete (the file it edits is gone), with the evidence that was checked. A
patch that no longer applies without a decision fails the check and is named,
so a stale series cannot go green by dropping patches.
`diagnose-patch-drift.sh` is the same check without the scratch worktree and
prints the worklist. The package smoke scripts check PKGBUILD, .SRCINFO,
dependencies, and package contents.

## Installer and ISO checks

~~~bash
bash installer/tests/run.sh
ci/verify-iso-structure.sh path/to/image.iso
~~~

The installer suite must finish with an explicit pass result. ISO structure
checks do not prove a first boot, so a release still needs a disposable VM or
physical-machine pass.

`installer/build-iso.sh` signs the ISO and its SBOM every time it builds one. A
release build signs with the key in `KIBAOS_ISO_SIGNING_KEY`, whose full
fingerprint must be in `KIBAOS_ISO_SIGNING_FINGERPRINT`. Any other build makes
a key for that build alone, signs with it, and destroys the private half, so
the artifact still has a signer without the release key leaving the build
machine. The public half is published beside the image as
`<image>.signing-key.gpg`, named in `<image>.build-info` by
`iso_signing_key` next to `iso_signing_fingerprint`, and
`ci/verify-iso-artifacts.sh IMAGE --require-signature` checks the signatures
against that file and nothing else. For a release build, whose ISO is signed by
the release key, `ci/release.sh stage` carries that key file into the release
assets, so a downloaded image and its `.signing-key.gpg` are enough to check it
without importing the repository key; an image signed by a per-build key is
still refused. `KIBAOS_ISO_RANDOM_SIGNING_KEY=0` turns the
per-build key off, and then `KIBAOS_REQUIRE_ISO_SIGNATURE=1` refuses to finish
an unsigned image. The build runs the artifact gate on its own output, so an
image that cannot be verified never reaches a release.

## Runtime checks

Use the host hypervisor to start a disposable guest, attach the exact image,
and run only the smoke options appropriate to that image. Keep credentials and
guest addresses out of logs and issue reports. The runtime check should cover
boot, login, core applications, network state, power actions, and clean
shutdown.

## Release hygiene

Before attaching an artifact, record the source revision, package lock, ISO
checksum, build metadata, and SBOM. Run the public documentation gate and
review every operational reference it reports. CI output is evidence for a
release, not a substitute for a release note written for users.
