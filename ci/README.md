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

## Repairing an imported tree

~~~bash
ci/repair-tree.sh --tree /path/to/chromium/src
~~~

The Lumen source import removed content in several independent ways, and each
one surfaces as a build failure far from the file that lost it: deleted include
lines, headers and sources those lines name that are not in the tree at all
(`mojo/public/cpp/system/handle_signal_tracker.h`, restored from the mirror or,
when the build has none, from the pinned copy in `ci/missing-includes/`),
emptied files the build needs whole, tracked files truncated after the sync,
stripped GN value lines and emptied or short rust crate lists, and deleted
`import()` targets. `ci/repair-tree.sh` is the one entry point: it
walks every directory and every nested DEPS checkout and runs each repair in
the order where no stage undoes another. The package build and the
warm-checkout wrappers all call it, so a class is repaired on every path into
the build. `--report-only` names what it would do and writes nothing, and
`--strict` fails on a stage it cannot finish (the source check and the
vendored subtrees warn otherwise).

The include sweep, the missing-include restore and the GN aligner read upstream
content, and a later pass
without it cannot repeat their repairs, so the pass takes a mirror by default:
`chromium-mirror/` at this repository's root, a blobless, checkout-less clone
of Chromium with the revision `pins/chromium.sha` names fetched into it -- the
same fetch the CI jobs do. The package build points that default at
`${KIBAOS_WORKDIR}/chromium-mirror` instead (`build-kibaos.sh`), because inside
the build container the repository root is the mounted checkout owned by the
host user and the build user cannot clone into it; the CI workflow caches that
directory, so the clone is made once per pin and reused. The clone carries
the pinned tree's entries and no file content, so that the download stays the
files a repair compares rather than a checkout of Chromium. Reading a blob the
clone has never fetched is a server round trip of its own -- about a third of
a second against the Chromium remote, and a damaged checkout needs thousands
-- so the mirror-backed stages ask for the pinned tree's source-sized blobs
in one filtered fetch (`blob:limit=64k`), and the first of them records the
ref it warmed in the mirror's git directory, which the CI cache carries: the
include sweep, the missing-header restore and both GN stages share that
record, so every stage after the first, and the job that restores the cache,
read them from disk instead of asking again. A file above the limit still
arrives the one time it is read. The mirror is Chromium's own tree,
never the tree being repaired: restoring a file from the checkout it sits in
would put the import's own copy back. `--chromium`/`--ref` (`KIBAOS_CHROMIUM_MIRROR` and
`KIBAOS_CHROMIUM_REF`) name another mirror, `KIBAOS_CHROMIUM_MIRROR_DIR` and
`KIBAOS_CHROMIUM_REMOTE` move the default one, and a mirror that cannot be
fetched is a warning: those stages stay skipped, as they did before there was
a default. The header restore is the exception: `ci/missing-includes/` carries
the copies no mirror carries, so that stage runs with or without one and a
build with no network still gets the header its includes name rather than
failing in ninja thousands of targets later.

The GN repair is a pipeline. Discovery walks the tree and classifies each file
as it reaches it, and `--jobs` workers repair what it finds while the walk is
still going (default: up to 8). Every repair touches only its own file, so the
result does not depend on how the two sides interleave, only on how long the
pass takes.

Discovery is the slower half, and that has been measured rather than guessed:
Lumen at `main` with every `.gn`/`.gni` (4219 files) and its 8190 `.rs` sources,
on a four-core machine with Python 3.12 (median of three runs for `--check`,
mean of two for the full pass).

| Discovery | `--check`, no mirror | `--check`, with mirror | full repair pass |
| --- | --- | --- | --- |
| one thread | 3.44 s | 4.06 s | 8.9 s |
| two discovery threads | 4.07 s | 4.19 s | not measured |
| four discovery threads | 4.27 s | 4.36 s | 10.4 s |
| four discovery processes | 2.19 s | 2.30 s | 5.6 s |

Threads lose because `parses()` is pure Python and holds the GIL: the walk
itself is about 115 ms, the rest is the tokenizer, so extra threads only add
handoffs. Discovery therefore uses `--discovery-procs` (default: up to four
processes); `--discovery-procs 1` keeps it in one process for a builder that
cannot create a pool, which costs time but not correctness. Repair workers stay
threads, where the work is reads, diffs and `git show` rather than the parse.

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
