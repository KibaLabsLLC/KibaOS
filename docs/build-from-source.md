# Building KibaOS from source

This guide is for the person who has to build KibaOS on their own hardware,
because CI is not producing the image they need, or because they want to see
what goes into one. Official images are built by the workflow in
`.github/workflows/build.yml`; nothing here replaces that. What this guide
does replace is guessing: it says what the build needs, what each step
produces, and what to do when the patch series does not apply any more.

Read `AGENTS.md`, `CONTRIBUTING.md`, and `agent-context/build-and-patches.md`
first if you intend to change anything. This page is about running the build
as it is.

## What the build needs

A build of KibaOS is mostly a build of Lumen, which is a Chromium checkout
with the browser tree replaced by the Ash shell. That is what makes the
requirements larger than the project's size suggests.

| | What it means |
| --- | --- |
| Operating system | Arch Linux, or a container of one. The build tools come from pacman, pinned by `pins/arch.snapshot`, and `ci/host-packages.txt` is the list. |
| Source checkout | Tens of gigabytes. Lumen's tree is a Chromium-sized checkout; the CI cache holds it as an entry of about 8.8 GB compressed, and on disk it is far larger. |
| Build directory | Larger again. GN and ninja write object files beside the source tree, and that directory is the one that grows during the compile. |
| Free disk on one drive | Plan for well over 100 GB on a single drive. The source, the build directory, the package build trees and the ISO staging are what fill it, and the source and build directory are the two big ones; keep both on the same drive. |
| Memory | 16 GB is the floor. The workflow adds an 8 GB swap file before it starts, because Chromium's final link is the largest memory step in the build and its runner has no swap at all. 32 GB is comfortable. |
| Cores | 8 or more. CI gives the compile a 32 vCPU runner, a six hour job, and a wait window of 340 minutes under it. A machine with 4 cores will not finish inside that window. |
| Time | A desktop with 8 to 16 cores: most of an evening, plus the dependency sync. A laptop with 4 to 8 cores and 16 GB: an overnight run, and possibly two if the link starts swapping. |

The compile is not cached. The repository cache keeps the Chromium checkout
and depot_tools between CI runs, but GN gets no compiler wrapper, so every
object is compiled in the build that needs it. A second build is faster only
because the checkout and its dependencies are already there.

## What CI runs on

Knowing this helps judge whether your machine can finish:

- The job is labelled `ubuntu-latest` in `.github/workflows/build.yml` and
  runs on a large runner: the workflow's own comment names the Blacksmith
  runner, 32 vCPU and a large local disk.
- The build container is started detached and the job waits on it
  (`ci/wait-for-build.sh`), with a 350 minute step timeout and a 340 minute
  window inside the six hour job.
- The container is built from `ci/builder.Dockerfile`: the pinned Arch base
  image by digest plus `ci/host-packages.txt`, so the toolchain is not
  installed again on every run.
- An 8 GB swap file is created on the large `/mnt` scratch disk before the
  build starts, and the build work goes there rather than to the runner's
  small root disk.
- The ISO is built by the same workflow, in a QEMU guest with KVM as a smoke
  test, which is the step that proves a first boot.

A laptop is not going to match this. It can finish, but it will take the
evening, and the two settings that matter are swap and cores, not patience.

## The steps, in order

The commands below assume an Arch Linux host and a checkout of this repository.
Root is needed for the steps that create a build root or an image, and `makepkg`
must not have it: a package build as root is refused, which the steps below
respect. Run them from the top of the checkout.

### 1. The Lumen checkout

~~~bash
ci/bootstrap-chromium-src.sh --run --verify-series
~~~

This resolves Lumen `main` HEAD, checks that commit out, resolves Lumen's
`DEPS` with `ci/resolve-deps.py`, and then verifies the patch series against
that tree. There is no Lumen pin file: each run builds the commit main points
at when the run starts. A checkout already at that commit with a finished
dependency sync is reused rather than fetched and synced again, which is what
makes a second run cheap.

What it produces:

- the tree at `$KIBAOS_BOOTSTRAP_TARGET/src`, at the commit that was checked out,
- `.kibaos-bootstrap-revision` beside it, holding that revision,
- a verification line: `Patch series applied cleanly: N patches (M skipped)`.

That last line is the one to read carefully. `M skipped` is not a warning in
CI, it is part of a green result, and a skipped patch is a patch whose
behavior is not in the tree.

The bootstrap always follows Lumen `main`. There is no environment variable to
name another branch or commit. A build that follows `main` is not
reproducible: the branch, and the patches that apply to it, can move between
two runs.

### 2. The patch worklist

~~~bash
ci/diagnose-patch-drift.sh --tree "$KIBAOS_BOOTSTRAP_TARGET/src"
~~~

This is the tool for the line above. It checks every patch in `patches/SERIES`
in order against the tree's index, applies each one that fits, and prints one
line per patch:

~~~
apply	0005-skip-device-checks.patch	-	-
apply	0010-geolocation-default.patch	-	-
skip	0161-kiba-start-menu-icon.patch	lumen/shelf/shelf.cc	142
20 apply, 9 skip
~~~

The fields are status, patch name, the first file that failed, and the hunk's
first line in that file. `-` means the patch applied, or that the failure
named no file of its own (a whitespace error, for example). The last line is
the count. `--verbose` prints the failure output for each skip, and `--json`
prints the same thing as one object.

It exits 0 when everything applies and 1 when anything skips, so it can be run
in a loop while a series is rebased. The check is against the tree's index,
which the bootstrap leaves at the checked-out commit, so it is not affected by
a working copy that already carries the series, and it writes nothing into the
tree.

A skip here is a build that will fail later, at the member or the symbol the
skipped patch was supposed to define. That is why the nine skips in the last
failing run mattered more than the compile error they produced: the error was
real, but it was a symptom forty thousand lines away from its cause.

### 3. The package build

The one-command route is `build-kibaos.sh`, which does the bootstrap above,
builds the Arch build root, builds every package, signs the repository and
assembles the ISO:

~~~bash
sudo -E bash build-kibaos.sh
~~~

The step-by-step route is what the rest of this guide assumes, because a
failed step is easier to read on its own:

~~~bash
sudo -E bash ci/bootstrap-arch-root.sh
CHROME_SRC="$KIBAOS_BOOTSTRAP_TARGET/src" \
  KIBAOS_WORKDIR="$HOME/kibaos-work" \
  bash ci/build-private-repo.sh
~~~

`ci/bootstrap-arch-root.sh` creates a pacman build root from
`pins/arch.snapshot`, so the packages build against the same archive the ISO
installs from. It runs as root. The hardening packages, including the custom
kernel and SELinux policy stack, are built first by
`ci/build-hardening-packages.sh` inside that root. `ci/build-private-repo.sh`
builds the packages
listed in it, including `chromiumos-ash`, whose `build()` compiles the Lumen
tree, and writes them to `$REPO_DIR` (by default `./private-repo`) as a
`kibaos-core` pacman repository. It runs as your own user, not root: `makepkg`
refuses to build as root, which is a rule the build relies on rather than
works around.

Two details cost people a build if they meet them unprepared:

- `CHROME_SRC` has to point at the tree from step 1. The `chromiumos-ash`
  `PKGBUILD` builds the binary in that tree, and a path to a different tree
  compiles the wrong source.
- The compile runs `ninja -j"$(nproc)"` in `chromiumos-ash/PKGBUILD`. The
  bootstrap's `--jobs`/`KIBAOS_BOOTSTRAP_JOBS` only affects dependency
  fetching. To compile with fewer jobs and less memory pressure, give the build
  fewer CPUs instead: run it in a container with a CPU quota, or under
  `taskset -c 0-7`.

### 4. The installer image

`installer/build-iso.sh` stages the archiso profile, copies the signed
repository into it, builds the image, and signs the result. With
`KIBAOS_IMAGE_MODE=installer` the medium names itself as an installer in its
file name, its application id and its boot menu entry.

~~~bash
sudo -E env \
  KIBAOS_ARCH_SNAPSHOT="$(cat pins/arch.snapshot)" \
  KIBAOS_REPO_DIR="$PWD/private-repo" \
  KIBAOS_ISO_VERSION=2026.12 \
  KIBAOS_IMAGE_MODE=installer \
  KIBAOS_RELEASE_CHANNEL=candidate \
  KIBAOS_GUI_RELEASE=1 \
  KIBAOS_ALLOW_UNSIGNED=1 \
  bash installer/build-iso.sh
~~~

That produces `kibaos-installer-2026.12-x86_64.iso` in the output directory
(`$KIBAOS_ISO_OUTPUT_DIR`, by default under `$KIBAOS_INSTALLER_WORK_ROOT`),
with the sidecars the artifact gate expects: `.sig`, `.sha256`, `.build-info`,
`.sbom.spdx.json` and its `.sig`, and `.signing-key.gpg`. It runs the artifact
gate on its own output before it returns, so an image that cannot be verified
does not reach you as a finished build.

`KIBAOS_ALLOW_UNSIGNED=1` is for a repository you built yourself: the
release key is not in this tree. A build that is meant to be published signs
with `KIBAOS_REPO_KEY`, `KIBAOS_REPO_FINGERPRINT`, and for the image
`KIBAOS_ISO_SIGNING_KEY` with its full fingerprint in
`KIBAOS_ISO_SIGNING_FINGERPRINT`.

## When a patch legitimately has to be rebased

A patch that no longer applies is not always a mistake: Lumen `main` can move,
and a patch may need to follow the code it changes. The procedure is the same
either way, and it is the only one that keeps the series verifiable.

1. **Rebase against the tree the bootstrap checks out.** The series is
   verified against Lumen `main` HEAD, so work in a tree at that commit:
   `ci/bootstrap-chromium-src.sh --run` and nothing later. Rebasing against a
   newer commit produces a patch that is correct for a tree nobody builds.
2. **Apply the patch by hand.** Apply the patches before it, then the one you
   are fixing, and edit the tree until the behavior is there. Leave the changes
   in the working copy: `ci/export-chromium-diff.sh` reads them from there.
3. **Regenerate the patch with the tool, not with an editor.**
   `ci/export-chromium-diff.sh --force <slug> <paths>` writes
   `patches/NNNN-<slug>.patch` with the repository's style: no mail preamble
   (the preamble test fails on one), and eight lines of context by default.
   Hand-editing a patch is how a hunk loses the line a fixture checks for.
4. **Re-run the worklist.** `ci/diagnose-patch-drift.sh` must end in
   `N apply, C carried, O obsolete, 0 drift`. `ci/verify-patch-series.sh`
   prints the same four counts and fails while any patch is drift, so the two
   must agree. A patch that no longer applies is either carried by the tree or
   obsolete for it, and `patches/STATUS` is where that is written down with
   the evidence; the two checks fail on a patch that has no decision there,
   and on a decision that has gone stale.
5. **Re-run the trim.** `ci/refresh-bootstrap-series.sh` applies the series
   in a sparse worktree at the checkout's HEAD and copies only the patch-owned
   files into the checkout, so the tree the next compile reads is exactly the
   series. `ci/refresh-bootstrap-series.sh --check` then reports whether it
   already does, without writing.
6. **Never hand-edit `patches/generated/`.** It is machine-produced content:
   the next run of the tooling that writes it replaces whatever is there.
7. **When Lumen `main` moves,** check the series against the new commit again
   with steps 4 and 5, and re-check `patches/STATUS` against the new tree: a
   line there is about one commit, and a patch it records as carried or
   obsolete may apply again, or a patch that still applies may stop doing so.
   There is no Chromium pin: the version is the Lumen tree's own, and
   `ci/verify-release-identity.sh` reads it from the tree.

A patch that is no longer wanted is removed from `patches/SERIES` in the same
change as the patch file, with the reason in the commit message. A patch that
stays in the series while it skips is the state `ci/diagnose-patch-drift.sh`
exists to end.

## A Windows host with a second drive

A Windows machine can run this build, but not on the drive Windows is installed
on. A WSL2 distribution and the Docker Desktop disk image both live there by
default, and a checkout of this size does not fit beside them. If the system
drive has less than about 40 GB free and a second drive has the room, move the
distribution and the image first, then keep the build itself on the second
drive.

Throughout this section, `X:` stands for a directory on the drive with room for
the build, and `<distro>` stands for the name `wsl --list` prints for the
distribution. Both are yours to fill in: what the move buys is space, not a
particular folder name.

### Move the WSL2 distribution to the other drive

Check what is installed and what version of WSL is running:

~~~powershell
wsl --list --verbose
wsl --version
~~~

`wsl --version` fails on the old inbox WSL. Update it with `wsl --update`
from the Microsoft Store build, which is what makes the newer commands
available.

If `wsl --help` lists `--manage`, the whole move is one command, and it keeps
the distribution's name, files and default user. `--move` arrived in WSL
2.3.11, so a build older than that needs the export and import route below.

~~~powershell
wsl --terminate <distro>
wsl --manage <distro> --move X:\WSL\<distro>
~~~

Otherwise export it, remove it, and import it where there is room. The export
is the only copy once the distribution is unregistered, so check its size
first, and check that the destination drive has room for the export and the
imported disk at the same time:

~~~powershell
wsl --terminate <distro>
wsl --export <distro> X:\WSL\<distro>.tar
wsl --unregister <distro>
wsl --import <distro> X:\WSL\<distro> X:\WSL\<distro>.tar --version 2
~~~

`--version 2` is the part that matters: the build needs systemd, and WSL 1
does not have it. An imported distribution starts as root, so set the default
user back in `/etc/wsl.conf` inside it:

~~~ini
[user]
default=yourname
~~~

Then `wsl --terminate <distro>` once and open it again; the setting is read at
start. Delete the exported `X:\WSL\<distro>.tar` after the distribution
starts and your files are there.

### Move the Docker Desktop disk image

If the build runs in the container, Docker's disk image is the other large
file on the system drive, and it grows by tens of gigabytes during a build.
Move it with Docker Desktop's own setting, never by moving the file by hand:

1. Settings, then Resources, then Advanced, then Disk image location.
2. Choose a folder on the other drive, then Apply and restart.

The image is under `%LOCALAPPDATA%\Docker\wsl\disk` until it is moved.
Moving the file with a file manager makes Docker Desktop lose track of it; the
setting copies it and keeps it registered.

### Keep the build on the other drive

Three paths decide where the gigabytes land, and all three have to be on the
drive with room:

- the checkout, which is `$KIBAOS_BOOTSTRAP_TARGET` and the repository clone
  itself,
- the work root, `$KIBAOS_WORKDIR`, which holds the build directory, the
  package build trees, the archiso staging and the ISO output,
- `TMPDIR`, which `mktemp` uses for patch worktrees and which a patch series
  refresh writes a few gigabytes into.

Inside WSL each Windows drive appears under `/mnt/`, and that mount is a
shared filesystem rather than a Linux one, so building across it is slower
than building on the distribution's own disk. Keep the clone and
`$KIBAOS_WORKDIR` inside the distribution (which is on the second drive
after the move above), and copy only the finished ISO out to the shared drive
when the build is done.

### Add swap

16 GB of RAM is the floor for this build, and Chromium's final link is where a
machine near the floor shows it. Give the WSL2 virtual machine swap by putting
this in `%UserProfile%\.wslconfig`, then `wsl --shutdown` and start the
distribution again:

~~~ini
[wsl2]
memory=12GB
processors=8
swap=24GB
swapFile=X:\\WSL\\swap.vhdx
~~~

`swap` defaults to a quarter of the memory WSL2 is given, which is not enough
for the link. `swapFile` keeps the swap disk on the drive with room; left
unset it lands beside the distribution on its own drive, which is also fine
after the move above. Memory is worth limiting rather than leaving to WSL2's
default of most of the machine, so Windows keeps enough to stay responsive
for the hours the build runs.

Then lower the compile's own parallelism as described in step 3: give it fewer
CPUs with `taskset`, or run the package build in a container with a CPU
quota. More swap turns an out-of-memory kill into a slow link; fewer jobs
turns it into a link that fits.

### What it costs

On a desktop with 8 to 16 cores and 32 GB, a first build is an afternoon and
the dependency sync is the part that is mostly download. On a laptop with 4 to
8 cores and 16 GB, expect an overnight build, and expect the ISO step to add
an hour on top: the image is squashed with xz, which is CPU-bound. A second
build on either machine is faster because the checkout and its dependencies
are already there, but the compile still starts from its first object.

## What the branch cannot fix by itself

The bootstrap checks out Lumen `main` HEAD and the series is verified against
that tree. The checkout is a statement about one tree, not a promise that the
patches in this repository still apply to it: if the series was rewritten
after that build, the tree is still the right tree and the series is still
wrong for it. `ci/diagnose-patch-drift.sh` is what answers that question on a
real tree, and only a compile answers whether the result links.

The other question is whether the tree and the package describe what the
build actually produced, and `ci/verify-release-identity.sh` is the check for
it. It needs no network and no build, and it is worth running before a long
one:

~~~bash
ci/verify-release-identity.sh --tree "$KIBAOS_BOOTSTRAP_TARGET/src"
~~~

It compares the version the tree carries in `chrome/VERSION` (or `VERSION`,
before the series is applied) with the `pkgver` in `chromiumos-ash`, and, when
the two version files differ, says so as a note instead of a failure. There is
no Chromium revision to compare: Lumen deletes `chrome/` and the rest of the
browser tree, so a Chromium revision would name a tree this build never
fetches. Without a tree, it checks the package and names the tree checks it
skipped.
