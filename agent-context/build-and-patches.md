# Build, Patches, and Pins

## Build Flow

`build-kibaos.sh` is the single orchestrator. Its stages, roughly in order:

1. **Arch build root** — `ci/bootstrap-arch-root.sh` creates a pacman-native
   build environment from `pins/arch.snapshot`.
2. **depot_tools + Lumen bootstrap** — `ci/bootstrap-chromium-src.sh` clones
   `KibaLabsLLC/Lumen` (`KIBAOS_LUMEN_REPOSITORY`, default branch `main`) into
   the build tree, resolves its `DEPS` with `ci/resolve-deps.py`, and verifies
      the patch series will apply. `ci/system-tools.sh` links the build root's
   own `gn` and `ninja` packages into the checkout and has the resolver skip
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
   The pruner also took lines out of the GN files gn loads and out of the
   `sources`/`inputs` lists gnrt generates. `ci/repair-tree.sh` is the entry
   point the package build and both warm-checkout wrappers run: it walks every
   directory and every nested DEPS checkout and runs the GN repair everywhere
   in one pass, so a file the series does not name is repaired on every build
   rather than on the next build that stops. It aligns the value lines it puts
   back against a chromium mirror -- Chromium's own tree at `pins/chromium.sha`,
   fetched blobless into `chromium-mirror/` at this repository's root (the
   package build moves that default to `${KIBAOS_WORKDIR}/chromium-mirror`, the
   one directory the container's build user owns, and the workflow caches it),
   and never against the checkout being repaired: restoring a line from the
   tree it sits in would adopt the pruner's own copy. The rust crate lists are
   refilled from the vendored crates whether or not a mirror is there. A mirror
   that cannot be fetched is a warning, and the files only upstream can align
   are reported as skipped. `--report-only` lists what it would do, and the GN
   repair is fatal, so a file that does not parse stops the build there instead
   of hours into ninja nowhere near the cause. Both GN stages ask for the
   pinned tree's source-sized blobs in one filtered fetch (`blob:limit=64k`)
   and record the ref they warmed beside the mirror, so the second reads them
   from disk; the package build runs the pass immediately before `gn gen`, so
   a crate the series does not name is refilled from its vendored tree on every
   build, mirror or no mirror.
3. **Patch series** — the patches in `patches/SERIES` are applied to the
   Lumen tree. `ci/verify-patch-series.sh` and `ci/refresh-bootstrap-series.sh`
   manage this; the series is the integration contract between the two repos.
4. **Source packages** — `kibaosfs` and `chromiumos-ash`
   (`ci/build-kibaosfs-package.sh`, `ci/build-current-chromiumos-ash-package.sh`).
   The Ash package compiles the Lumen tree via `build-chromeos-ash.sh` /
   GN into the desktop binary and resources.
5. **Candidate repo + ISO** — built packages go into a pacman repo
   (`ci/build-private-repo.sh`, release variants), then ISO assembly,
   verification (`ci/verify-iso-*.sh`), SBOM, and checksums.

Docker-based local build (from `CONTRIBUTING.md`):

```bash
docker run --rm --privileged -v "$PWD:/w" -e RUN_NUM=local \
  archlinux:latest /w/build.sh
```

Note: CONTRIBUTING refers to `build.sh`; in the current tree the entry point
is `build-kibaos.sh` (plus `build-chromeos-ash.sh` for the Ash compile step).
Full builds need Docker, ~15 GB free space, and Linux.

## The Patch Series

- `patches/SERIES` is the authoritative ordered list. Every patch must be
  listed; CI verifies the series applies cleanly against the pinned Lumen
  revision.
- Naming is sentence-style and describes the behavior the patch produces
  (e.g. `0071-files-a-cut-file-stays-dimmed.patch`). Match the tone and
  numbering when adding patches.
- The `00xx-files-*` range builds the KibaOS Files app port inside Ash;
  `0162`–`0188` reconcile the build after the `chrome/` cut (GN parse fixes,
  dropped chrome dependency edges, restored protos/buildflags, the GN list
  entries the pruner emptied, a multiline `read_file` that lost its path
  argument when the toolchain stamp line was pruned (`0188`), and two headers
  whose whole body was a single include); `0900` is the GN evaluation
  convergence step that runs last.
- A header whose whole body was one `#include` does not survive the import as
  a stripped file, it survives as an empty one. Two of those are in the
  production graph and are patched, `testing/gtest/include/gtest/gtest_prod.h`
  (`0186`, the `FRIEND_TEST` macro) and `net/http/oblivious_http_config.h`
  (`0187`, the quiche oblivious-HTTP key config that syncs from `DEPS`). A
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
  patch rather than by `ci/repair-pruned-gn.py`: the tool adopts an upstream
  line only when every path it names exists in the checkout, and
  `third_party/libc++` and `third_party/libc++abi` arrive from `DEPS`. That is
  why `0184` declares their sources; without it each archive is built empty
  and every executable fails to link on `std::__Cr` symbols.
- The one exception is a gnrt rust crate's `sources`/`inputs` list that the
  pruner emptied to `[]` or left short of the vendored crate's `src/` tree:
  those lists still parse, so the tool used to leave them alone and the build
  died later in `rustc_wrapper.py` on files rustc had discovered and GN never
  declared. It now refills them in the same run — sources from the vendored
  crate's `src/`, inputs from the pinned upstream or, when no mirror is
  reachable, from the non-`.rs` files under that same `src/` tree plus the
  files its sources read with `include!` from the roots beside it, which is
  what gnrt's `extra_input_roots` names — and keeps an input only when its
  path exists in the checkout. `read-fonts` failed at target 2955 of 27921 on
  `generated_os2.rs` for exactly that reason: its `extra_input_roots` are
  `../generated` and `../data/generated`, so no file under `src/` names them
  and a mirror-less build left `inputs = []`; the tool now follows each
  source's `include!` paths out to those roots. Without the local fallback a
  build whose mirror fetch failed still refilled `sources` and left `inputs`
  empty:
  `cxxbridge_cmd`'s `crate_root` compiled and rustc then failed the target on
  the seventeen `include_str!` headers GN had never been told about. A short
  list a patch writes from a smaller vendored crate is completed, not trusted:
  the pruned `utf8_iter` list named three of the crate's seven `.rs` files, so
  it failed at target 1763 of 27921 on `str.rs`, `basic.rs`, `handler.rs` and
  `macros.rs`. `0181`, `0182` and `0185` stand as written. The `chromiumos-ash` package
  build runs it, through `ci/repair-tree.sh`, immediately before `gn gen`, so
  a crate the series does not name is refilled from its vendored tree on every
  build, mirror or no mirror.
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
