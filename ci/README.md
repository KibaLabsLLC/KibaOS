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

In the workflow these run as parallel jobs, the installer suite in four
shards, and a final `ci-ok` job passes only when every other job passed. That
is the check to require on a branch. Actions are pinned by commit, and the
package job builds in an Arch container pinned by digest, against the Arch
archive snapshot in `pins/arch.snapshot`.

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

verify-patch-series.sh checks that the pinned Chromium source and patches/SERIES
describe the same tree. A patch that no longer applies is reported and skipped
so one stale repair does not stop the check. The package smoke scripts check
PKGBUILD, .SRCINFO, dependencies, and package contents.

## Repairing a pruned GN tree

~~~bash
ci/repair-tree.sh --tree /path/to/chromium/src
~~~

The Lumen source import stripped value lines out of the GN files gn loads and
emptied or short-listed the `sources`/`inputs` lists gnrt generates. The first
class stops `gn gen`; the second only fails in `rustc_wrapper.py`, thousands of
targets later, on files rustc discovered and GN never declared. The package
build and the warm-checkout wrappers all call `ci/repair-tree.sh`, so a file
found in one directory is repaired in every directory in one pass.

The repair aligns the lines it puts back against a chromium mirror by default:
`chromium-mirror/` at this repository's root, a blobless, checkout-less clone
of Chromium with the revision `pins/chromium.sha` names fetched into it -- the
same fetch the CI jobs do. The package build points that default at
`${KIBAOS_WORKDIR}/chromium-mirror` instead (`build-kibaos.sh`), because inside
the build container the repository root is the mounted checkout owned by the
host user and the build user cannot clone into it; the CI workflow caches that
directory, so the clone is made once per pin and reused. Reading a blob the
clone has never fetched is a server round trip of its own, so the two GN stages
ask for the pinned tree's source-sized blobs in one filtered fetch
(`blob:limit=64k`) and record the ref they warmed in the mirror's git
directory, which the cache carries: the second stage reads them from disk
instead of asking again. The mirror is Chromium's own tree, never the tree
being repaired. `--chromium`/`--ref` (`KIBAOS_CHROMIUM_MIRROR` and
`KIBAOS_CHROMIUM_REF`) name another mirror, `KIBAOS_CHROMIUM_MIRROR_DIR` and
`KIBAOS_CHROMIUM_REMOTE` move the default one, and a mirror that cannot be
fetched is a warning: the rust crate lists are still refilled from the vendored
crates, and the files only upstream can align are reported as skipped rather
than guessed at. `--report-only` names what it would repair and writes
nothing, and the GN repair is fatal, so a file that does not parse stops the
build there rather than hours into ninja.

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
