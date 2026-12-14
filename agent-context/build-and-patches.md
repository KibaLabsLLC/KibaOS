# Build, Patches, and Pins

## Build Flow

`build-kibaos.sh` is the single orchestrator. Its stages, roughly in order:

1. **Arch build root** — `ci/bootstrap-arch-root.sh` creates a pacman-native
   build environment from `pins/arch.snapshot`.
2. **depot_tools + Lumen bootstrap** — `ci/bootstrap-chromium-src.sh` clones
   `KibaLabsLLC/Lumen` (`KIBAOS_LUMEN_REPOSITORY`, default branch `main`) into
   the build tree, resolves its `DEPS` with `ci/resolve-deps.py`, and verifies
      the patch series will apply. A checkout already at that branch HEAD that
   finished its `DEPS` sync is reused rather than fetched and synced again, so
   the warm tree stays the tree the last run compiled. `ci/system-tools.sh`
   links the build root's own `gn` and `ninja` packages into the checkout and
   has the resolver skip
   Chromium's prebuilt copies of those two, so only tools pacman does not
   provide are downloaded; Chromium's prebuilt Clang/LLVM toolchain is always
   kept, because the tree's build config pins and asserts that exact clang, and
   anything an earlier bootstrap put in its path is cleared first. A package
   that cannot do the job keeps Chromium's copy instead (an older `gn` cannot
   read the tree's list-form `script_executable`), the package build stops at
   once on such a `gn` link instead of retrying the build, and
   `KIBAOS_SYSTEM_TOOLS=0` keeps the downloads. An object `DEPS` ships
   unarchived (`buildtools/linux64-format`'s `clang-format` is the one the
   build spawns) is installed executable, the bit gclient takes from the
   object's `x-goog-meta-executable`; a tree synced before the resolver set it
   is repaired in place on the next run rather than downloaded again, so the
   build does not stop on `Permission denied` from a tool that is present and
   correct.
3. **Patch series** — the patches in `patches/SERIES` are applied to the
   Lumen tree. `ci/verify-patch-series.sh` and `ci/refresh-bootstrap-series.sh`
   manage this; the series is the integration contract between the two repos.
4. **Source packages** — `kibaosfs` and `chromiumos-ash`
   (`ci/build-kibaosfs-package.sh`, `ci/build-current-chromiumos-ash-package.sh`).
   The Ash package compiles the Lumen tree via `build-chromeos-ash.sh` /
   GN into the desktop binary and resources. The compile is not cached: GN gets
   no `cc_wrapper`, so every object is compiled in the build that needs it.
   What CI carries between runs is depot_tools alone. The Chromium checkout,
   8.8 GB with its out tree, is not cached: it is fetched for the pin on every
   run, because it does not fit the 10 GB repository cache limit beside the
   builder image layers and its entries evicted one another. The build runs in a container
   the job starts detached and waits on (`ci/wait-for-build.sh`), so a job that
   is cancelled does not take the compile with it, but nothing of the compile
   survives the run.
5. **Candidate repo + ISO** — built packages go into a pacman repo
   (`ci/build-private-repo.sh`, release variants), then ISO assembly,
   verification (`ci/verify-iso-*.sh`), SBOM, and checksums.

Docker-based local build (from `CONTRIBUTING.md`):

```bash
ci/build-in-docker.sh
```

The script tags the image built from `ci/builder.Dockerfile` — the pinned Arch
base plus `ci/host-packages.txt` — with a digest of the Dockerfile, the package
list and the base image, and reuses that tag until one of them changes. A tag
this machine does not have is first restored from the published repository
(`KIBAOS_BUILDER_REGISTRY`, by default `ghcr.io/kibalabsllc/kibaos-builder`),
so a new machine or a pruned daemon downloads the image instead of installing
the toolchain again; only a changed input builds one. Both the workflow and a
local build push that tag to the same repository (a push without a login only
warns, since the image is already local), and `ci/build-in-docker.sh
--print-tag` prints the published reference, so the workflow names its image
and the cache beside it from the script's hash instead of a second copy; it
refuses to print when no registry is set. The workflow also keeps a build cache beside
each tag (`<digest>-cache`) and restores it before building, so it never
skips the build and still starts from the layers that tag describes. The
GHCR package starts private; a public package restores without a login. It then runs `build-kibaos.sh` inside it
(plus `build-chromeos-ash.sh` for the Ash compile step). Full builds need Docker, ~15 GB free space, and
Linux.

## The Patch Series

- `patches/SERIES` is the authoritative ordered list. Every patch must be
  listed; CI verifies the series applies cleanly against the pinned Lumen
  revision.
- Naming is sentence-style and describes the behavior the patch produces
  (e.g. `0131-the-power-menu-offers-sleep.patch`). Match the tone and
  numbering when adding patches.
- Nothing patches `ui/file_manager` any more: the Lumen tree no longer carries
  it. The KibaOS Files window is a page built from `files-app/` by
  `ci/build-files-page.sh` and placed into `resources.pak` by
  `ci/build-files-pak.sh`, so the patches from `0039` to `0088` (the old
  in-tree port and the upstream app patches under it) and `0154` were removed
  from the series, with the fixtures that only asserted their text.
  `0162`–`0172` reconcile the build after the `chrome/` cut (GN parse fixes,
  dropped chrome dependency edges, restored buildflags and imports); `0900`
  is the GN evaluation convergence step that runs last. `0166`, `0167`,
  `0173`–`0178` and `0180`–`0188` stopped applying to the Lumen tree and were
  removed from the series. `0102`, `0110`, `0111`, `0117`, `0146` and `0157`
  patched `components/exo` and the ARC compat-mode manager, neither of which
  the Lumen tree carries any more, and left the series for the same reason;
  `0016` lost only its two `components/exo/wayland/wl_compositor` hunks and
  keeps the DRM, GPU and Linux-on-ChromeOS build fixes it was written for.
- A header whose whole body was one `#include` does not survive the import as
  a stripped file, it survives as an empty one. Two of those are in the
  production graph, `testing/gtest/include/gtest/gtest_prod.h` (the
  `FRIEND_TEST` macro) and `net/http/oblivious_http_config.h` (the quiche
  oblivious-HTTP key config that syncs from `DEPS`); the patches that restored
  them (`0186`, `0187`) no longer apply and are out of the series. A
  file the import deleted outright is neither emptied nor stripped, and nothing
  in the build puts it back: `connector.h` includes
  `mojo/public/cpp/system/handle_signal_tracker.h`, the header is not in the
  checkout at all, and the first translation unit to reach the connector stops
  on `file not found`; a header like that has to come from the series. The
  other emptied headers are upstream placeholders (an empty
  `device/fido/fido_parsing_utils.h`, the generated `*_autogen.h` files) or
  are included only by tests and fuzzers (`testing/gtest/*.h`,
  `testing/gmock/*.h`, `testing/libfuzzer/proto/lpm_interface.h`), which the
  shell target does not build.
- List entries whose paths only exist after dependency sync are restored by a
  patch: `third_party/libc++` and `third_party/libc++abi` arrive from `DEPS`.
  That is why `0184` declares their sources; without it each archive is built
  empty and every executable fails to link on `std::__Cr` symbols.
- `patches/generated/` holds machine-produced content. Do not hand-edit it;
  regenerate via CI tooling instead.

## Pins

`pins/` pins the exact upstream inputs for reproducible builds:

- `chromium.sha` / `chromium.version` / `chromium.provenance` — the Lumen
  upstream snapshot the series is verified against.
- `arch.snapshot` — the Arch package set for the build root and ISO.
- `kibaos-release.gpg` — release signing key.

Changing a pin changes what every patch must apply to. Update pins only with a
matching re-verification of the patch series (`ci/refresh-bootstrap-series.sh`,
`ci/verify-patch-series.sh`) and call it out explicitly in the PR.

## CI and Gates

GitHub Actions builds official ISOs on a manual dispatch of
`.github/workflows/build.yml`, publishes them to SourceForge, and boots each one
in QEMU with KVM for the desktop screenshots. Key gates to keep green:

- `ci/verify-patch-series.sh` — series applies and stays ordered; a patch that
  no longer applies is reported and skipped rather than stopping the check.
- `ci/source-integrity-gate.sh` / `ci/public-release-leak-gate.sh` — no
  secrets, private paths, or non-public references leak into artifacts.
- `ci/chromium-candidate-gate.sh` — Lumen snapshot promotion.
- `ci/iso-install-smoke.sh`, `ci/iso-upgrade-smoke.sh`, `ci/vm-smoke.sh` —
  boot/install/upgrade verification.
- `ci/public-docs-gate.sh` — public documentation checks.

When touching build scripts, run the narrowest relevant script locally first;
most accept `KIBAOS_*` environment variables documented in their headers.
