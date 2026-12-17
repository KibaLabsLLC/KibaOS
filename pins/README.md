# What this directory pins

Every input a build fetches, in a file of its own, so that nothing has to parse
a sentence to find a revision, and compared where a comparison is possible so
that two of them cannot drift apart quietly.

Lumen is the tree a build compiles, and `lumen.sha` is the one file that
decides which tree that is:

- `lumen.sha` is a Lumen commit, forty hex characters and nothing else.
  `ci/bootstrap-chromium-src.sh` fetches it, checks it out, and refuses to
  substitute another revision for it, so it is the file that decides what
  anybody following the documented build path actually gets. It holds the tree
  the series is verified against, and it moves only together with a patch
  series checked against that revision again: `ci/verify-patch-series.sh`
  proves the series applies to it, and `ci/diagnose-patch-drift.sh` names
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
  A tree whose `VERSION` is ahead of `chrome/VERSION` is a tree ahead of its
  pin, and moving the pin is what closes that gap; `ci/verify-release-identity.sh`
  says so as a note rather than as a failure.

`ci/verify-release-identity.sh` checks the Lumen pin, the tree's HEAD, the
version the tree carries and the version `chromiumos-ash`'s `PKGBUILD` and
`.SRCINFO` declare. None of those checks asks for a Chromium revision.

## Bumping the Lumen pin

1. `ci/verify-patch-series.sh` against the new commit. It fails while a patch
   that is not recorded as carried or obsolete in `patches/STATUS` has stopped
   applying, so a build cannot silently drop one and go green anyway.
2. `ci/verify-release-identity.sh --tree <bootstrap>/src`.
3. Move the package version if `chrome/VERSION` changed with it.

A pin is a claim about a tree, not about a branch. On 2026-12-13 Lumen main
carried a `lumen/ash_shell_init.cc` that asked for
`ash::kShellWindowId_DefaultContainer`, which Lumen had deleted, so a run that
followed the branch stopped compiling there; the pin at `84076ff9` still had a
glue file that built, and the pin moved to `db481d89`, the Lumen commit that
asks `desks_util::GetActiveDeskContainerId()` instead. Both ends of that move
are trees whose glue builds; the reason to take the newer one is that it is the
fix, and the series was checked against it again before the pin moved.

`arch.snapshot` is the Arch Linux Archive date that the ISO installs from and
that the CI package job builds against, in the archive's `YYYY/MM/DD` form.

`kibaos-release.gpg` is the public half of the release signing key
(fingerprint `BC390DCF360B2184DBBF008B8B2AB2EFE667CB69`), the same file each
release publishes as `kibaos-repository.gpg`. It lets CI and anybody else check
the hosted repository without a keyring. The private half never enters this
tree.
