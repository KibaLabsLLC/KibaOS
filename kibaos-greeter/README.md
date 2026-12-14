# kibaos-greeter

The graphical greeter for KibaOS, drawn with the installer's design system.

The parts that decide anything have no toolkit in them and can be driven to
their ends by a test on a machine with no display: `protocol.py` holds the
whole greetd conversation, `accounts.py` holds the rule for who counts as a
person, `sessions.py` holds the session picker. `app.py` is the part that
draws.

`kibaos_greeter/shared/` carries copies of the installer's tokens, brand
drawing, accessibility helpers, status readings and generated stylesheets.
They are copies because the installer exists only on the installation media
and the greeter exists only on the installed system, so neither can import the
other. `tests/shared_test.py` asserts every one is byte for byte identical to
its original, so they cannot drift apart quietly. If that test fails, copy the
file again rather than editing the copy.

## Running the tests

    ./run-tests.sh

The window test needs a compositor and starts a headless weston. It skips
loudly rather than failing when there is not one, and says so in its own line,
so a run with no runtime coverage cannot be mistaken for a run with it.

## Turning it on

This package does not switch the greeter. `kibaos.toml.example` is the greetd
configuration that uses it, and copying it over `/etc/greetd/kibaos.toml` is a
deliberate act. Keep `greetd-tuigreet` installed: it is the way in when the
graphical greeter will not start.

## When a sign in does not reach the desktop

greetd answers a sign in request with success as soon as the session command is
started, so the exit status of a desktop that died never reaches this screen.
What does reach it is a note the session writes before it exits, and that note
is the reason shown under the account list. Without it the screen after a failed
sign in is identical to the screen before it, which is a person retyping a
correct password until the machine locks them out.

The note lives in `/dev/shm/kibaos-session/last-attempt`, because the greeter
is not the user whose session failed and cannot read that user's home. It is one
boot's worth and it is ignored once it is a quarter of an hour old, so a machine
that works is never accused of a failure from yesterday. The same reason, with
the last lines of the desktop's own log, is appended to
`~/.local/state/kibaos/session.log` for the person whose session it was.

## When the desktop will not start at all

Add `kibaos.session=safe` to the kernel command line. The session wrapper reads
it (the same way the installer reads `kibaos.installer=`), asks Weston to
composite in software, and asks the desktop to keep a verbose log, which is
what says why on a machine whose GPU or driver the desktop cannot use.
`kibaos.session=verbose` keeps the GPU and only turns the logging up.
