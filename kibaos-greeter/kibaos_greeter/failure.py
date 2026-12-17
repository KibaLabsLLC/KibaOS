"""What the login screen says about the sign in that did not work.

The screen that comes back after a session dies is the same screen, on the
same machine, in the same place. That is the whole bug: a person cannot tell
a refused password from a desktop that started and crashed, so they type the
same password again, and the machine looks broken in a way that says nothing.

greetd cannot help. It answers a sign in request with success as soon as the
session command is started, and starts the greeter again when that command
exits, so the exit status of the desktop never reaches the screen. The session
writes a note about itself first, in a directory every account can read, and
this reads it.

No toolkit is imported here, so the rules about what a note may say can be
driven by a test on a machine with no display.
"""

from __future__ import annotations

import os
import time
from typing import Iterable

#: Where the session writes and the login screen reads. In `/dev/shm` because
#: the greeter is not the user whose session failed: the failed session's own
#: state directory is inside that user's home, and this screen cannot read it.
DEFAULT_PATH = "/dev/shm/kibaos-session/last-attempt"

#: How old a note may be before it is not about this attempt any more. A
#: machine that failed to sign in a quarter of an hour ago and has been used
#: since must not be accused of that failure when somebody signs out again.
MAX_AGE_SECONDS = 900

#: Every value is one line and no longer than this. The notes are written by
#: another program, and a login screen is not the place to render whatever it
#: wrote: a value is data, not markup.
MAX_VALUE = 256

#: The keys this screen knows. A note is a diagnostic, and an unknown key is
#: somebody else's business rather than something to show.
KNOWN = ("time", "epoch", "boot", "title", "reason", "advice", "kind",
         "detail", "user", "session", "command", "log", "output_log", "text")


class Failure:
    """One attempt that did not work, as the screen needs it."""

    __slots__ = ("kind", "title", "reason", "advice", "detail", "log",
                 "user", "epoch", "boot")

    def __init__(self, kind: str, title: str, reason: str, advice: str,
                 detail: str, log: str, user: str, epoch: int,
                 boot: str) -> None:
        self.kind = kind
        self.title = title
        self.reason = reason
        self.advice = advice
        self.detail = detail
        self.log = log
        self.user = user
        self.epoch = epoch
        self.boot = boot

    def __repr__(self) -> str:  # pragma: no cover - debugging only
        return f"Failure({self.kind!r}, {self.reason!r})"

    @property
    def worth_showing(self) -> bool:
        """Whether the note explains something a person could act on.

        A note with a kind and no reason is a note that would put an empty
        line under the account list, which reads as a screen that glitched.
        """
        return bool(self.reason.strip())


def _path(path: str | None = None) -> str:
    return (path or os.environ.get("KIBAOS_GREETER_FAILURE_FILE")
            or DEFAULT_PATH)


def _clean(value: str, limit: int = MAX_VALUE) -> str:
    """One line, no control characters, and bounded.

    The same rule `kibaos-session-error` applies when it writes the note, and
    applied again here: this file is writable by every account on the machine,
    so a screen that renders its values unfiltered is a screen any account can
    paint on. A control character becomes a space rather than nothing, so the
    words around it do not run together into a sentence nobody wrote.
    """
    kept = [" " if not character.isprintable() else character
            for character in value]
    return "".join(kept)[:limit].strip()


def _fields(lines: Iterable[str]) -> dict[str, str]:
    """The note as keys, first value winning.

    A repeated key is a malformed note, and the first value is the one the
    session wrote before anything else could add to it.
    """
    found: dict[str, str] = {}
    for line in lines:
        key, separator, value = line.rstrip("\n").partition("=")
        if not separator:
            continue
        key = key.strip()
        if key not in KNOWN or key in found:
            continue
        found[key] = _clean(value)
    return found


def _number(text: str) -> int | None:
    return int(text) if text.isdigit() else None


def _boot_id() -> str:
    try:
        with open("/proc/sys/kernel/random/boot_id", "r",
                  encoding="ascii", errors="replace") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def read(path: str | None = None, now: int | None = None,
         boot: str | None = None) -> Failure | None:
    """The last attempt, or nothing when there is nothing to say.

    Nothing to say covers a note that is missing, unreadable, from another
    boot, older than the age above, or one a future version of the session
    wrote with fields this screen does not understand.
    """
    where = _path(path)
    if not where or os.path.islink(where) or not os.path.isfile(where):
        return None
    try:
        with open(where, "r", encoding="utf-8", errors="replace") as handle:
            fields = _fields(handle)
    except OSError:
        return None

    epoch = _number(fields.get("epoch", ""))
    if epoch is None:
        return None
    current = now if now is not None else int(time.time())
    # A note from the future is a clock that moved, not an attempt that just
    # failed, and waiting for it to age out would mean showing it forever.
    if epoch > current + 60:
        return None
    if current - epoch > MAX_AGE_SECONDS:
        return None

    note_boot = fields.get("boot", "")
    this_boot = boot if boot is not None else _boot_id()
    if note_boot and this_boot and note_boot != this_boot:
        return None

    failure = Failure(
        kind=fields.get("kind", ""),
        title=fields.get("title", ""),
        reason=fields.get("reason", ""),
        advice=fields.get("advice", ""),
        detail=fields.get("detail", ""),
        log=fields.get("log", ""),
        user=fields.get("user", ""),
        epoch=epoch,
        boot=note_boot,
    )
    return failure if failure.worth_showing else None
