"""What this computer can sign you in to.

Almost every KibaOS machine has exactly one answer, and on those machines the
picker never appears. It exists for the machine that has two, and for the
machine whose KibaOS session is broken and whose owner needs the fallback that
is sitting right there in the same directory.

Desktop entry parsing only, no toolkit, so the rules can be tested against a
fixture directory.
"""

from __future__ import annotations

import os
import shlex
import shutil
from typing import Iterable

#: Where Wayland session entries live, and the KibaOS session's own file name.
#:
#: Two names for one session: the package installs the Wayland entry as
#: `chromiumos-ash.desktop`, and the source file it is built from is
#: `chromiumos-ash-wayland.desktop`. A machine carries one of them, and the
#: KibaOS session is the default choice either way. Matching only the source
#: name, which is what this did, put the machine's own session behind anything
#: whose name sorts earlier, on the one screen that decides what it starts.
SESSION_DIR = "/usr/share/wayland-sessions"
PREFERRED = ("chromiumos-ash.desktop", "chromiumos-ash-wayland.desktop")

#: The supervisor every session is started under, and what happens when it is
#: not installed. A wrapper that does not exist is a command that cannot exec,
#: and greetd answers a sign in request before it knows that: the desktop never
#: starts, the greeter comes back, and the screen is identical. So the wrapper
#: is only put in front of a session when it is there to run.
DEFAULT_WRAPPER = "/usr/bin/kibaos-session-supervisor"

#: Field codes a desktop entry Exec line may carry. None of them mean anything
#: to a session, and passing a literal "%U" to a compositor starts nothing.
FIELD_CODES = frozenset({"%f", "%F", "%u", "%U", "%d", "%D", "%n", "%N",
                         "%i", "%c", "%k", "%v", "%m"})


class Session:
    """One thing greetd can be asked to start."""

    __slots__ = ("ident", "name", "comment", "command")

    def __init__(self, ident: str, name: str, comment: str,
                 command: list[str]) -> None:
        self.ident = ident
        self.name = name
        self.comment = comment
        self.command = command

    def __repr__(self) -> str:  # pragma: no cover - debugging only
        return f"Session({self.ident!r}, {self.command!r})"

    def __eq__(self, other: object) -> bool:
        return (isinstance(other, Session) and other.ident == self.ident
                and other.command == self.command)


def _entries(directory: str) -> Iterable[tuple[str, dict[str, str]]]:
    try:
        names = sorted(os.listdir(directory))
    except OSError:
        return
    for name in names:
        if not name.endswith(".desktop"):
            continue
        try:
            with open(os.path.join(directory, name), "r",
                      encoding="utf-8", errors="replace") as handle:
                yield name, _parse(handle)
        except OSError:
            continue


def _parse(lines: Iterable[str]) -> dict[str, str]:
    """The Desktop Entry group only.

    Anything after a second group header is somebody else's business, and a
    key from an action group is not the session's Exec line.
    """
    values: dict[str, str] = {}
    inside = False
    for line in lines:
        line = line.strip()
        if line.startswith("[") and line.endswith("]"):
            inside = line == "[Desktop Entry]"
            continue
        if not inside or not line or line.startswith("#"):
            continue
        key, separator, value = line.partition("=")
        if not separator:
            continue
        key = key.strip()
        if key in values:
            continue
        values[key] = value.strip()
    return values


def _command(exec_line: str) -> list[str]:
    """The Exec line as an argument list, with field codes dropped."""
    try:
        parts = shlex.split(exec_line)
    except ValueError:
        return []
    return [part for part in parts if part not in FIELD_CODES]


def _usable(values: dict[str, str]) -> bool:
    if values.get("Hidden", "").lower() == "true":
        return False
    if values.get("NoDisplay", "").lower() == "true":
        return False
    try_exec = values.get("TryExec", "")
    if try_exec and shutil.which(try_exec) is None and not os.access(try_exec, os.X_OK):
        return False
    return bool(values.get("Exec"))


def sessions(directory: str | None = None) -> list[Session]:
    """Everything startable, KibaOS first.

    The preferred entry leads because on a machine with a fallback installed
    the KibaOS session is still the one somebody means when they press sign in
    without looking at the picker.
    """
    directory = directory or os.environ.get(
        "KIBAOS_GREETER_SESSION_DIR") or SESSION_DIR
    found: list[Session] = []
    for name, values in _entries(directory):
        if not _usable(values):
            continue
        command = _command(values.get("Exec", ""))
        if not command:
            continue
        found.append(Session(name, values.get("Name") or name.removesuffix(".desktop"),
                             values.get("Comment", ""), command))
    found.sort(key=lambda session: (session.ident not in PREFERRED,
                                    session.name.lower()))
    return found


def _supervisor_runable(path: str) -> bool:
    """Whether a wrapper that is named is actually there to be run.

    A wrapper is put in front of a session command, so a wrapper that cannot
    exec takes the whole sign in with it: greetd starts the command, the shell
    fails to exec it, and the greeter is back on the screen before anybody
    could have read anything. Resolving the path first also rejects a link
    that survived the package that owned its target.
    """
    return bool(path) and os.path.isfile(path) and os.access(path, os.X_OK)


def wrapped(command: list[str], wrapper: str | None = None) -> list[str]:
    """The session command as greetd should be given it.

    The supervisor is what lets a session restart as a unit instead of leaving
    a half dead compositor behind, so it belongs in front of every session the
    greeter starts, not only the KibaOS one.
    """
    explicit = wrapper is not None
    wrapper = wrapper if explicit else (os.environ.get(
        "KIBAOS_GREETER_WRAPPER", DEFAULT_WRAPPER))
    if not wrapper:
        return list(command)
    # A wrapper named by the caller is used as named, because a caller that
    # names one is testing or replacing it. The default is the one that has to
    # be there: it is a package's file, and on a machine where that package
    # installed nothing it is a command that cannot run.
    if not explicit and not _supervisor_runable(wrapper):
        return list(command)
    return [wrapper, *command]


def missing_supervisor() -> str:
    """The wrapper the machine should have and does not, or an empty string.

    The desktop still starts without it, and a desktop that starts is worth
    more than a sign in that cannot. What is lost is supervision: a desktop
    that dies is not restarted as a unit, and its reason is not written down
    where this screen can read it. So it is reported rather than fixed.
    """
    wrapper = os.environ.get("KIBAOS_GREETER_WRAPPER", DEFAULT_WRAPPER)
    if not wrapper or _supervisor_runable(wrapper):
        return ""
    return wrapper
