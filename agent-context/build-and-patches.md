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
   once on such a `gn` link instead of running the recovery loop, and
   `KIBAOS_SYSTEM_TOOLS=0` keeps the downloads. An object `DEPS` ships
   unarchived (`buildtools/linux64-format`'s `clang-format` is the one the
   build spawns) is installed executable, the bit gclient takes from the
   object's `x-goog-meta-executable`; a tree synced before the resolver set it
   is repaired in place on the next run rather than downloaded again, so the
   build does not stop on `Permission denied` from a tool that is present and
   correct.
   `ci/restore-truncated-sources.py --restore-dir third_party/abseil-cpp`
   puts the pinned `third_party/abseil-cpp` back when a checkout has lost or
   emptied part of it (which reads as undefined `ABSL_*` macros), deletions
   included, and re-applies the series' abseil hunks;
   `KIBAOS_RESTORE_ABSEIL=0` leaves it alone. Files that survived the import
   are not self-contained either: it dropped every `#include "absl/..."` line
   from that directory, every quoted `#include "..."` line from
   `third_party/protobuf`, and every quoted include from `base/`, `build/` and
   `base/allocator/partition_allocator/src/partition_alloc`, and, in the
   third batch, every quoted include from `third_party/zlib`. It also took
   the quoted includes out of `third_party/libxml` -- the seven
   `#include "private/..."` lines in `src/HTMLtree.c`, three in `src/SAX2.c`
   and the rest across 28 files -- which is what left those objects compiling
   a header that looked intact and no longer included what it used. So
   `ci/restore-imported-includes.py` puts the 4,488 abseil lines in
   `ci/abseil-includes.json`, the 5,929 protobuf lines in
   `ci/protobuf-includes.json`, the 722 `base/` lines in
   `ci/base-includes.json`, the 28 `build/` lines in
   `ci/build-includes.json`, the 1,842 partition_alloc lines in
   `ci/partition-alloc-includes.json`, the 51 zlib lines in
   `ci/zlib-includes.json` and the 119 libxml lines in
   `ci/libxml-includes.json` back where the Chromium copy has them, inside the
   `#if` that needs them and with their blank lines. The libxml manifest names
   all 28 files that lost includes, not only the three the build stopped on,
   so a tree built without a mirror comes back whole rather than one failing
   object at a time. Every other directory the desktop executable compiles
   lost the same lines, and each has a manifest of its own: the shell and its
   platform tree (`ci/ash-includes.json`, `ci/chromeos-includes.json`,
   `ci/ui-includes.json`, `ci/components-includes.json`,
   `ci/services-includes.json`, `ci/media-includes.json`,
   `ci/net-includes.json`, `ci/cc-includes.json`, `ci/gpu-includes.json`,
   `ci/mojo-includes.json`, `ci/device-includes.json`,
   `ci/skia-includes.json`, `ci/crypto-includes.json`,
   `ci/sandbox-includes.json`, `ci/ipc-includes.json`, `ci/url-includes.json`),
   the headers the shell reaches through them (`ci/content-public-includes.json`,
   `ci/blink-public-includes.json`, `ci/extensions-common-includes.json`), and
   the third-party libraries they pull (`ci/crashpad-includes.json`,
   `ci/opus-includes.json`, `ci/ipcz-includes.json`,
   `ci/libpng-includes.json`, `ci/fontconfig-includes.json`,
   `ci/boringssl-includes.json`, `ci/expat-includes.json`,
   `ci/jsoncpp-includes.json`). The set is the dependency closure of the
   `chrome` executable, which is `lumen/main.cc` plus `//ash` and never
   `//chrome`: blink appears only as its `public/` headers because the renderer
   is not built, and the browser-only trees (blink's sources, `remoting/`,
   `pdf/`) have no manifest. Several of those directories carry some of
   Lumen's own later Chromium code, so a manifest restores the include lines
   and leaves the rest of each file exactly as Lumen has it; the counts are
   what the import removed, not a promise that every file matches the pin byte
   for byte. The zlib manifest names
   the whole subtree rather than the file that failed first, and it carries
   the `#   include "inffixed.h"` inside `#else /* !BUILDFIXED */` as well as
   the five includes above it: `fixedtables()` assigns `lenfix` and `distfix`
   in `inflate.c`'s own translation unit, so restoring the content of
   `ci/zlib-inffixed.h` without that line leaves the tables undeclared and
   the file still fails. Its pattern is a bare quoted include rather than
   `absl/`, because zlib includes `zutil.h` and friends by relative name, and
   its `baseline` is `pins/chromium.sha`, which matches Lumen's copy once the
   quoted includes are removed in 23 of its 29 files; the other six keep a
   later revision's code between the same include blocks. A manifest
   lists one directory, and `ci/base-includes.json` leaves
   `base/allocator/partition_allocator/src/partition_alloc` to the manifest
   that already owned it and records that exclusion, so no file is claimed
   twice. The first two directories come out byte for byte as Chromium ships
   them; the rest are repaired against the Chromium revision the import came
   from, which each
   manifest records in its `baseline`, so every file keeps its own revision's
   lines and takes back only that revision's includes. Regenerate the manifest
   when the import moves, always against the imported revision and never
   against Chromium main: main's files have moved on, so a manifest built from
   it restores headers a file did not have yet and misses ones it did, which
   is how `partition_address_space.cc` came to be built without
   `partition_alloc/internal/page_allocator_internal.h`. A manifest names the
   directory it repairs, the include lines it owns, and for each block the two
   lines it sat between and the occurrence of that pair -- counted in the tree
   as the repair finds it, because a run taken out from between two blank
   lines leaves those lines adjacent and makes the pair more common there --
   and is rebuilt by `--generate` from Chromium's copy and Lumen's rather than
   edited; the repair itself is a fixed order of rules (already there, then
   the recorded pair, then its last occurrence, then the top of the file, then
   the line above), so the same tree always produces the same result and a
   second run writes nothing. A block with nowhere to go stops the build and
   names itself instead of being guessed at, and a file Lumen has already
   restored is left exactly as it is. `--sweep` needs no manifest at all:
   given the chromium mirror and the ref it carries (the
   `KIBAOS_CHROMIUM_MIRROR`/`KIBAOS_CHROMIUM_REF` pair, and by default the
   blobless `chromium-mirror/` the pass fetches at `pins/chromium.sha` itself
   (the package build moves that default to `${KIBAOS_WORKDIR}/chromium-mirror`,
   the one directory the container's build user owns, and the workflow caches
   it),
   as the CI jobs do -- it holds the tree's entries but no file content until
   a repair reads a file), it compares every source file in the tree
   with the mirror's copy, so a directory nobody has written a manifest for
   yet is repaired on the same build. Files whose bytes match are skipped
   without a diff, files the mirror does not carry are left alone, and only
   deleted runs that held an include are put back, so Lumen's own edits
   between those blocks survive. A blobless mirror answers a file it has never
   fetched with one server round trip of its own, which on a damaged checkout
   is thousands of them, so the sweep, the missing-header restore and both GN
   stages first ask for the pinned tree's source-sized blobs in one filtered
   fetch (`blob:limit=64k`) and read them from disk. The ref that fetch warmed
   is recorded beside the mirror, which every one of those stages shares, so
   the stages after the first and a cached clone read it from disk rather than
   fetching again; a file above the limit still arrives the one time it is
   read, and a file whose include lines are all still there is skipped before
   the diff. The manifests stay for the bootstrap, which has no mirror, and
   for pinning a revision a moved mirror no longer carries. `ci/repair-tree.sh` is the entry point the package build and both
   warm-checkout wrappers run: it walks every directory and every nested DEPS
   checkout and runs the vendored-subtree and source restores, the include
   manifests and sweep, the GN repairs and, with a mirror, the deleted
   `import()` targets in the order where no stage undoes another, so a class
   found anywhere is repaired everywhere in one pass. A dependency's own GN
   generator template is not scanned: SwiftShader's
   `third_party/llvm-16.0/scripts/template_BUILD.gn` carries `%$%`
   substitutions in place of the sources its generator splices in, `gn` never
   loads it, and counting it as a broken GN file added a skipped entry no
   repair could ever clear. `--report-only` lists
   what it would do and `--strict` fails on a stage it cannot finish. A header
   whose includes are still missing fails its first user on
   `ABSL_NAMESPACE_BEGIN` or on a protobuf type (see the
   `abseil-cpp` section below), and partition_alloc's own `check.cc` on
   `CheckError` and `PA_BUILDFLAG`. The source check runs first because it
   restores from HEAD and would throw away an include repaired before it, and
   the GN repairs run last for the same reason.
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
  a stripped file, it survives as an empty one: there is nothing left for the
  sweep to put back into place. Two of those are in the production graph and
  are patched, `testing/gtest/include/gtest/gtest_prod.h` (`0186`, the
  `FRIEND_TEST` macro) and `net/http/oblivious_http_config.h` (`0187`, the
  quiche oblivious-HTTP key config that syncs from `DEPS`). The `base/`
  facades that lost their one include the same way (`base/memory/raw_ptr.h`,
  `raw_ref.h`, `raw_ptr_cast.h`, `raw_ptr_exclusion.h` and
  `base/trace_event/base_tracing_forward.h`) need no patch:
  `ci/base-includes.json` restores them on every build path, mirror or not.
  A file the import deleted outright is neither emptied nor stripped, and no
  stage looked for one until the build did: `connector.h` includes
  `mojo/public/cpp/system/handle_signal_tracker.h`, `ci/mojo-includes.json`
  puts the line back, and the header is not in the checkout at all, so the
  first translation unit to reach the connector stops on `file not found`.
  `ci/restore-missing-includes.py` resolves every quoted include beside the
  file that names it and then from the source root, and restores a target the
  tree lacks from the same mirror at the pin, scanning each restored file in
  turn; `ci/repair-tree.sh` runs it right after the include stages, so the
  include that names the file is already back, and a generated target is
  reported rather than guessed at. A target no mirror carries is read from
  `ci/missing-includes/` instead, so the stage runs with or without a mirror:
  a build with no network still gets the header its include names, where it
  used to come back with the include line and stop in ninja at the first
  translation unit that reached the connector.
  The other emptied headers are upstream placeholders (an empty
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
