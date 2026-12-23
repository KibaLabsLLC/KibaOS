# Lumen, KibaDE, and the Chrome Cut

This is the most important architecture document in this folder. If an agent
understands one thing about KibaOS, it should be this.

## What Lumen Is

[Lumen](https://github.com/KibaLabsLLC/Lumen) is the KibaOS windowing
compositor. It is an experimental fork of Chromium that keeps:

- `ash/` — the Ash window manager (the Chrome OS shell)
- `aura/` — the Aura windowing library
- `chromeos/` — ChromeOS platform components, rebranded for KibaOS
- the build system and dependency trees those need

…and **deletes the entire `chrome/` directory**. The browser is not built,
not shipped, and not referenced. What remains is compiled into an executable
target that is still *named* `chrome` (for GN/build compatibility with the
upstream tree), but it is not a browser — it is the KibaDE desktop process.

## Why Chrome Is Cut

In upstream Chromium, `chrome/browser/` is the layer that implements Ash's
feature surface: it owns every `ShellDelegate` sub-delegate, backs them with
browser services, and pulls the entire UI/omnibox/tab/download stack with it.
For KibaOS that layer is the wrong product: users get the desktop (KibaDE),
not a web browser with a desktop attached.

Removing `chrome/` buys:

- a dramatically smaller build and attack surface,
- no browser UI, omnibox, or settings surfaces to hide or rebrand,
- a hard boundary: anything Ash needs must be re-implemented deliberately.

The cost is that Ash no longer has a natural implementation of its delegate
interfaces. Lumen fills that hole with **shell delegation glue**.

## The Replacement: Shell Delegation Glue

Ash never talks to Chrome directly. Every Ash feature that needs platform
behavior asks an abstract delegate interface (`ash::ShellDelegate` and its
sub-delegates). Lumen satisfies those interfaces with its own implementations,
wired to the KibaOS platform layer instead of a browser.

All of this lives in `lumen/` in the Lumen repository:

| File | Role |
| --- | --- |
| `lumen/main.cc` | Entry point. Boots base, logging, the glue layer, and the Ash shell. |
| `lumen/lumen_shell_delegate.{h,cc}` | `LumenShellDelegate`, the `ash::ShellDelegate` implementation, plus one minimal sub-delegate class per Ash feature. |
| `lumen/kibaos_shell_glue.{h,cc}` | `kibaos::ShellGlue` — owns the delegate, initialises KibaOS path/environment utilities, hands the delegate to Ash. |
| `lumen/kibaos_paths.{h,cc}` | KibaOS filesystem path resolution. |
| `lumen/kibaos_environment.{h,cc}` | KibaOS environment/session state helpers. |
| `lumen/ash_shell_init.{h,cc}` | `AshShellInit` — creates `ShellInitParams`, starts Ash, runs the UI loop, tears down. |

### Startup Order (lumen/main.cc)

1. `base::AtExitManager` and `base::CommandLine::Init`.
2. Logging to stderr.
3. `kibaos::ShellGlue glue; glue.Init()` — must complete **before** Ash shell
   creation; it instantiates `LumenShellDelegate` and initialises the KibaOS
   path/environment utilities.
4. `base::SingleThreadTaskExecutor` with `MessagePumpType::UI`.
5. `kibaos::AshShellInit` creates the shell, calls `TakeShellDelegate()` to
   hand `LumenShellDelegate` over to `ash::Shell`, and runs the message loop.

`ShellGlue` must be constructed before `ash::Shell::CreateInstance` and
destroyed after `ash::Shell::DeleteInstance`.

### The Sub-Delegates

`LumenShellDelegate` implements one `Create*()` factory per Ash feature:
capture mode, clipboard history, clipboard image model, coral, game dashboard,
accelerator prefs, accessibility, back-gesture nudge, media notifications,
nearby share, saved desks, system sounds, tasks, tab strip, focus mode, user
education, and scanner.

The design rule for every one of them: **degrade gracefully, never crash.**
Each factory returns a minimal implementation — empty lists, null child
delegates, no-op actions — so the shell boots and works without a browser.
Browser-backed behavior (tasks sync, nearby share transfer, capture mode
upload, and so on) is intentionally inert until something replaces it. When a
new `Create*Delegate()` appears in `ash/shell_delegate.h`, the Lumen build
breaks until `LumenShellDelegate` grows a matching minimal implementation.
That is by design: the delegate file is the compatibility seam between Ash and
KibaOS.

### GN Targets (lumen/BUILD.gn)

- `lumen_shell_delegate` — source_set for the delegate alone, kept separate so
  `kibaos_glue` can depend on it without a circular dep through the executable.
- `kibaos_glue` — the path/environment/shell-glue source_set.
- `ash_shell_init` — shell bootstrap (currently `testonly`).
- `chrome` — the executable from `main.cc` (currently `testonly`).

`ash_shell_init` and the executable are `testonly` because Lumen reuses Ash's
test compositor and fake display delegates for its in-process graphics
transport. Wiring a production KibaOS graphics/display transport is the known
TODO that unlocks shipping this outside test builds.

## The Gummi Assistant: Daemon, Client, Card

`kibaos-kai` ships `kibavoiced` (owns `org.kibaos.Kiba` at `/org/kibaos/Kiba`,
interface `org.kibaos.Kiba1`), the `kibavoice` engine CLI, and the mascot art at
`/usr/share/kibaos/gummi.png`. The shell side is
`0189-the-assistant-has-a-card.patch`, a KibaOS patch over Lumen in three
pieces:

1. **The bus client** — `lumen/kibaos_assistant_client.{h,cc}`, in the
   `kibaos_glue` source set (`lumen/BUILD.gn`; deps `//base` and `//dbus`). It
   connects to `org.kibaos.Kiba`, `/org/kibaos/Kiba`, `org.kibaos.Kiba1` and
   uses this part of the surface `kibaos-kai/org.kibaos.Kiba1.xml` defines:
   - methods `Talk()`, `Stop()`, `SetLevelStream(b)`;
   - properties `State`, `Status`;
   - signals `StateChanged(s, s)`, `WakeHeard()`, `Transcribed(s)`,
     `Answered(s, s)`, `Level(d, d, d, d)`.

   The rest of the interface (`Ask`, `SetMuted`, `Muted`, `Ready`) has no caller
   in the card, so the client does not carry it.

   The name is bus-activatable through `data/org.kibaos.Kiba.service`, which the
   package installs, so nothing in Lumen has to start it: asking for `State` at
   login is what brings it up. The client uses a private session-bus connection,
   so a session without a session bus gets no card rather than no desktop.
   `Level` is turned on with `SetLevelStream(true)` only while the card is
   visible and off when it closes — the daemon streams it at about 30 Hz and
   stays quiet otherwise.

2. **The card** — `ash/system/kibaos/assistant_card.{h,cc}` with its own
   `ash/system/kibaos/BUILD.gn` target, the way
   `0161-kiba-start-menu-icon.patch` patches `ash/shelf/home_button.cc`. It is
   plain Views rather than a tray bubble: the shell hands it Ash's root window,
   which keeps the target off `//ash` so it cannot re-enter the shell that draws
   it. It is a frameless translucent window at
   `ui::ZOrderLevel::kFloatingWindow` that never takes activation, sits above
   the bottom centre, opens on `WakeHeard`, closes on `Stop` or after the
   assistant goes idle, shows `Status` while `State` is `setup` or
   `unavailable`, and treats a click on the mascot as `Talk()` when idle and
   `Stop()` while speaking.

   `lumen/kibaos_assistant.{h,cc}` wires the client to the card, and
   `AshShellInit::Init()` creates it once `ash::Shell` exists — before that
   there is no root window to parent it to — and drops it in `Shutdown()` before
   the shell destroys its windows.

3. **The art** — the card loads `/usr/share/kibaos/gummi.png` at runtime, from
   the tree the shell already reads its own art out of (`default-wallpaper.png`,
   `Xresources`, `gtk-4.0/`). It reads it once and caches the image; if it is
   missing or does not decode, the card draws without the mascot instead of
   failing:

   ```cpp
   std::string bytes;
   base::ReadFileToString(base::FilePath("/usr/share/kibaos/gummi.png"), &bytes);
   gfx::Image image = gfx::Image::CreateFrom1xPNGBytes(base::as_byte_span(bytes));
   gfx::ImageSkia mascot = gfx::ImageSkiaOperations::CreateResizedImage(
       image.AsImageSkia(), skia::ImageOperations::RESIZE_BEST,
       gfx::Size(kMascotDip, kMascotDip));
   ```

   Do not embed the PNG the way the start icon does: the mascot is shipped art
   that KibaOS can replace, so it has to be read from disk. The card is the only
   reader of that path today; keep the install path stable and point new
   consumers at it rather than at a package-private copy.

The patch is checked to apply to the `lumen/` files as Lumen's `main` has them
(`git apply --check --whitespace=error-all`), and the APIs it calls were read
off the Lumen tree. **It has not been compiled**: this repository has no
Chromium checkout, so building `//lumen` is the first thing to do before the
card is assumed to work.

## Where KibaDE Fits

KibaDE is the desktop environment users see: the KibaOS shell, its apps, and
its look. Lumen is its foundation — the Ash window manager, driven by
`LumenShellDelegate`, is what draws the desktop, shelf, launcher, and system
UI. Everything KibaDE-specific that Ash needs is delivered through the glue
layer (`kibaos_shell_glue`, `kibaos_paths`, `kibaos_environment`) and through
KibaOS patches, never through a browser. Release packaging for the desktop is
handled from this repository (see `kibaos-full/` and `ci/release.sh`, which
publishes to `KibaLabsLLC/KibaOS`).

## How KibaOS Builds It

- `build-kibaos.sh` bootstraps the Lumen source via
  `ci/bootstrap-chromium-src.sh` (`KIBAOS_LUMEN_REPOSITORY`; it always follows
  Lumen `main`),
  resolves its `DEPS` with `ci/resolve-deps.py`, then builds the
  `chromiumos-ash` Arch package from the result.
- `patches/SERIES` is applied on top of the Lumen tree. The `0162`–`0172`
  range is the chrome-cut reconciliation: it keeps GN parsing and targets
  working without `chrome/` (dropping chrome dependency edges, restoring
  pruned protos/buildflags/visibility lists). Patch content must therefore
  never assume `chrome/` exists.
- `chromiumos-ash/PKGBUILD` builds the desktop package, and the session
  scripts in that directory launch it under labwc at login.

## Rules of Thumb for Agents

- To change shell behavior in KibaOS, change a **delegate** (in Lumen or a
  KibaOS patch). Never propose re-adding `chrome/` or pulling browser
  components in to "fix" a missing feature — implement it in the glue layer.
- New Ash delegate interfaces need a new minimal `Lumen*Delegate` in
  `lumen/lumen_shell_delegate.cc`, degrading gracefully per the rule above.
- The executable is named `chrome` but is not Chrome; do not "restore" browser
  behavior because of the name.
- KibaOS-side feature work (Files app, greeter, session scripts, helpers) does
  not belong in Lumen; keep the seam clean.
