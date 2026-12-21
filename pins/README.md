# What this directory pins

Every input a build fetches, in a file of its own, so that nothing has to parse
a sentence to find a revision, and compared where a comparison is possible so
that two of them cannot drift apart quietly.

There is no Lumen pin here any more. `ci/bootstrap-chromium-src.sh` resolves
Lumen `main` HEAD and checks that commit out, so each build compiles the tree
main points at when the run starts. `KIBAOS_LUMEN_REVISION` names one commit
for a single run. A build with no pin is not reproducible: main, and the
patches that apply to it, can move between two runs. `ci/verify-patch-series.sh`
proves the series applies to the tree, and `ci/diagnose-patch-drift.sh` names
every patch that no longer does.

There is no Chromium pin here any more. `chromium.sha`, `chromium.version` and
`chromium.provenance` used to sit beside the Lumen pin, naming a Chromium
revision and the version it carried. Lumen is not a Chromium checkout: it
deletes `chrome/` and the rest of the browser tree, so a Chromium revision
names a tree this build never fetches. The two pins were free to disagree
while nothing compared them, they did, and the artifact was not traceable to a
source. The version is the tree's own now, which is the only place it can come
from.

## The version comes from the Lumen tree

A Lumen tree carries two version files, and they answer two different
questions:

- `VERSION` is the version the fork's upstream history is at.
- `chrome/VERSION` is the version the built binary carries. The patch series
  writes it (`patches/0170`), and `chromiumos-ash`'s `pkgver` must equal it.
  A tree whose `VERSION` is ahead of `chrome/VERSION` is a tree ahead of the
  version the package carries; `ci/verify-release-identity.sh` says so as a
  note rather than as a failure.

`ci/verify-release-identity.sh` checks the tree's HEAD, the version the tree
carries and the version `chromiumos-ash`'s `PKGBUILD` and `.SRCINFO` declare.
None of those checks asks for a Chromium revision.

## When Lumen main moves

1. `ci/verify-patch-series.sh` against the new commit. It fails while a patch
   that is not recorded as carried or obsolete in `patches/STATUS` has stopped
   applying, so a build cannot silently drop one and go green anyway.
2. `ci/verify-release-identity.sh --tree <bootstrap>/src`.
3. Move the package version if `chrome/VERSION` changed with it.

On 2026-12-13 Lumen main carried a `lumen/ash_shell_init.cc` that asked for
`ash::kShellWindowId_DefaultContainer`, which Lumen had deleted, so a build of
main stopped compiling there. A pin used to hold the build at a tree whose glue
built. There is no pin now: the build follows main, so a broken main stops the
build until Lumen fixes it or the series is refreshed.

`arch.snapshot` is the Arch Linux Archive date that the ISO installs from and
that the CI package job builds against, in the archive's `YYYY/MM/DD` form.

`kibaos-release.gpg` is the public half of the release signing key
(fingerprint `048C8D8F72232DA8EB9021826F3ADAA910402491`), the same file each
release publishes as `kibaos-repository.gpg`. It lets CI and anybody else check
the hosted repository without a keyring. The private half never enters this
tree.
