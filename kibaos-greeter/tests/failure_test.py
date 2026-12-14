#!/usr/bin/env python3
"""What the login screen says about the sign in that did not work.

The screen after a failed sign in is the same screen, on the same machine, in
the same place, and that is the failure these rules are about. greetd answers a
sign in request with success before it knows whether the session started, so
the only reason this screen can show is the one the session wrote down first.
That note is a file in a directory every account can write, which makes it
untrusted input that a login screen renders: the rules here are about what a
note is allowed to say.
"""
from __future__ import annotations

import os
import sys
import tempfile

HERE = os.path.dirname(os.path.realpath(__file__))
PACKAGE = os.path.normpath(os.path.join(HERE, ".."))
sys.path.insert(0, PACKAGE)

from kibaos_greeter import failure as F  # noqa: E402

FAILURES: list[str] = []
CHECKS = 0
NOW = 1_800_000_000
BOOT = "boot-a"


def check(condition: bool, message: str) -> None:
    global CHECKS
    CHECKS += 1
    if not condition:
        FAILURES.append(message)


def note(body: str) -> str:
    """A note in a temporary directory, as the session writes it."""
    holder = tempfile.TemporaryDirectory()
    path = os.path.join(holder.name, "last-attempt")
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(body)
    note.holders.append(holder)
    return path


note.holders = []  # type: ignore[attr-defined]


def read(body: str, **options):
    return F.read(note(body), now=NOW, boot=BOOT, **options)


def test_a_note_the_session_wrote_is_read() -> None:
    found = read(
        "time=2026-12-13T12:00:00+00:00\n"
        f"epoch={NOW - 5}\n"
        f"boot={BOOT}\n"
        "title=KibaOS could not start the desktop\n"
        "reason=The compositor exited before a usable desktop appeared.\n"
        "advice=Check the saved report and coredump.\n"
        "kind=compositor-failed\n"
        "detail=status=134\n"
        "user=eli\n"
        "session=3\n"
        "log=/home/eli/.local/state/kibaos/session.log\n"
        "text=last line\n")
    check(found is not None, "a note the session wrote was not read at all")
    if found is None:
        return
    check(found.reason.startswith("The compositor exited"),
          f"the reason did not survive: {found.reason!r}")
    check(found.advice.startswith("Check the saved report"),
          f"the advice did not survive: {found.advice!r}")
    check(found.kind == "compositor-failed",
          f"the kind did not survive: {found.kind!r}")
    check(found.detail == "status=134",
          f"the detail did not survive: {found.detail!r}")
    check(found.user == "eli", f"the user did not survive: {found.user!r}")
    check(found.log.endswith("session.log"),
          f"the log path did not survive: {found.log!r}")
    check(found.epoch == NOW - 5, f"the epoch is {found.epoch}")


def test_a_value_is_one_line_and_bounded() -> None:
    """A note is written by another program and drawn by this one."""
    found = read(
        f"epoch={NOW}\n"
        "reason=first\tsecond\x1b[2Jthird\n"
        f"advice={'a' * 400}\n")
    check(found is not None, "a note with a tab in it was thrown away")
    if found is None:
        return
    check("\t" not in found.reason and "\x1b" not in found.reason,
          f"a control character reached the screen: {found.reason!r}")
    check(found.reason == "first second [2Jthird",
          f"a tab or escape was not made safe: {found.reason!r}")
    check(len(found.advice) == F.MAX_VALUE,
          f"a value is {len(found.advice)} characters, and the cap is "
          f"{F.MAX_VALUE}")


def test_an_unknown_key_is_not_shown() -> None:
    found = read(f"epoch={NOW}\nreason=real\ninjected=<b>bold</b>\n")
    check(found is not None, "the note was thrown away over an unknown key")
    if found is not None:
        check(not hasattr(found, "injected"),
              "an unknown key became a field on the screen")


def test_a_repeated_key_keeps_the_first_value() -> None:
    """The session writes first, and anything appended is not it."""
    found = read(f"epoch={NOW}\nreason=the real one\nreason=a later one\n")
    check(found is not None, "a note with a repeated key was thrown away")
    if found is not None:
        check(found.reason == "the real one",
              f"a later value replaced the reason: {found.reason!r}")


def test_a_note_from_another_boot_is_ignored() -> None:
    found = F.read(note(f"epoch={NOW}\nboot=an-older-boot\nreason=x\n"),
                   now=NOW, boot=BOOT)
    check(found is None,
          "a note from an earlier boot was shown, so today's machine is "
          "accused of yesterday's failure")


def test_an_old_note_is_ignored() -> None:
    fresh = read(f"epoch={NOW - F.MAX_AGE_SECONDS + 1}\nreason=x\n")
    check(fresh is not None, "a note inside the age limit was thrown away")
    old = read(f"epoch={NOW - F.MAX_AGE_SECONDS - 1}\nreason=x\n")
    check(old is None, "a note older than the limit was shown anyway")


def test_a_note_from_the_future_is_ignored() -> None:
    """A clock that moved is not an attempt that just failed."""
    found = read(f"epoch={NOW + 3600}\nreason=x\n")
    check(found is None, "a note dated an hour ahead was shown")


def test_a_note_with_nothing_to_say_is_ignored() -> None:
    check(read(f"epoch={NOW}\nadvice=do something\n") is None,
          "a note with no reason was shown as a sentence with no words in it")
    check(read(f"reason=a reason\n") is None,
          "a note with no epoch was shown")
    check(read("") is None, "an empty note was shown")


def test_a_missing_or_linked_note_is_not_a_crash() -> None:
    holder = tempfile.TemporaryDirectory()
    note.holders.append(holder)
    absent = os.path.join(holder.name, "nothing")
    check(F.read(absent, now=NOW, boot=BOOT) is None,
          "a missing note produced something to show")
    target = os.path.join(holder.name, "elsewhere")
    with open(target, "w", encoding="utf-8") as handle:
        handle.write(f"epoch={NOW}\nreason=linked\n")
    link = os.path.join(holder.name, "link")
    try:
        os.symlink(target, link)
    except (OSError, NotImplementedError):
        # A machine that cannot make one cannot be attacked with one either.
        return
    check(F.read(link, now=NOW, boot=BOOT) is None,
          "a note that is a link was followed")


def test_the_path_can_be_named() -> None:
    """One reader for one path, and the path can be a test's own."""
    holder = tempfile.TemporaryDirectory()
    note.holders.append(holder)
    path = os.path.join(holder.name, "named")
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(f"epoch={NOW}\nreason=named\n")
    check(F.read(path, now=NOW, boot=BOOT) is not None,
          "a note named by its path was not read")
    saved = os.environ.get("KIBAOS_GREETER_FAILURE_FILE")
    os.environ["KIBAOS_GREETER_FAILURE_FILE"] = path
    try:
        found = F.read(now=NOW, boot=BOOT)
        check(found is not None and found.reason == "named",
              "the environment did not name the note")
    finally:
        if saved is None:
            os.environ.pop("KIBAOS_GREETER_FAILURE_FILE", None)
        else:
            os.environ["KIBAOS_GREETER_FAILURE_FILE"] = saved
    check(F._path(None) != "",
          "there is no default path for a machine nobody configured")


def main() -> int:
    tests = sorted(name for name in globals() if name.startswith("test_"))
    for name in tests:
        globals()[name]()
    ran = sorted(name for name in globals() if name.startswith("test_"))
    if ran != tests:
        print(f"greeter-failure: {len(tests)} tests found and {len(ran)} ran",
              file=sys.stderr)
        return 1
    for holder in note.holders:  # type: ignore[attr-defined]
        holder.cleanup()
    if FAILURES:
        for failure in FAILURES:
            print(f"greeter-failure: {failure}", file=sys.stderr)
        return 1
    print(f"greeter failure test: PASS ({CHECKS} checks, {len(tests)} tests)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
