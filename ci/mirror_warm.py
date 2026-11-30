#!/usr/bin/env python3
"""The one fetch that gives a blobless chromium mirror its source-sized blobs.

The mirror `ci/repair-tree.sh` fetches, and the CI jobs cache, is a blobless
clone: it carries the pinned tree's entries and no file content, so git
answers a file it has never fetched with a server round trip of its own --
measured at about a third of a second against the Chromium remote, and a
damaged checkout has thousands of files to read. That, not the diff or the
parse, is what made a pass take an hour.

So each mirror-backed stage asks for the pinned tree's source-sized blobs in
one filtered fetch (`blob:limit=64k`), and records the ref it warmed beside
the mirror's git directory, which the CI cache carries. The marker is shared
by every stage -- the include sweep, the missing-header restore and both GN
stages -- so the first stage of a repair-tree pass pays for the pack and the
rest read it from disk, on that run and on a run that restores the cache. A
file above the limit still arrives the one time it is read, and a mirror that
already holds every blob (a full clone) is left alone.
"""
import os
import subprocess
import sys

# The size the warm fetch asks for in one pack: every normal source file is
# below it, so the stages read the mirror's side locally, and the binaries and
# generated tables above it stay lazy (there are few, and one is one read).
WARM_BLOB_LIMIT = "64k"
# Beside the mirror's git directory: the ref and limit a successful warm fetch
# brought in, so every stage after the first -- and a run that restores a
# cached mirror -- does not fetch again.
WARM_MARKER = "kibaos-sweep-warm"


def git_dir(chromium):
    """The mirror's git directory, wherever its worktree and checkout put it."""
    proc = subprocess.run(["git", "-C", chromium, "rev-parse",
                           "--absolute-git-dir"], capture_output=True)
    if proc.returncode != 0:
        return None
    return proc.stdout.decode("utf-8", "replace").strip() or None


def promisor_mirror(chromium):
    """True when the mirror fetches a file's content the first time it reads it."""
    proc = subprocess.run(["git", "-C", chromium, "config", "--bool",
                           "remote.origin.promisor"], capture_output=True)
    return proc.returncode == 0 and proc.stdout.strip() == b"true"


class BlobWarm:
    """The one fetch that gives a blobless mirror its source-sized blobs.

    A stage that can put the download beside local work starts it before that
    work and finishes it before its first upstream read, so the fetch overlaps
    the scan instead of following it. `finish` is idempotent: a caller may run
    it on the way in and again when it leaves, and only the first call waits.
    """

    def __init__(self, proc=None, marker=None, wanted=None):
        self.proc = proc
        self.marker = marker
        self.wanted = wanted

    @property
    def started(self):
        return self.proc is not None

    def finish(self):
        if self.proc is None:
            return
        proc, self.proc = self.proc, None
        _, error = proc.communicate()
        if proc.returncode != 0:
            # The tail of git's own message, not the whole transfer's: the
            # reason is the last fatal: line, and the stage still runs.
            lines = [line.strip() for line in
                     error.decode("utf-8", "replace").splitlines()
                     if line.strip()]
            reasons = [line for line in lines
                       if "fatal:" in line or "error:" in line]
            detail = reasons[-1] if reasons else (lines[-1] if lines else "")
            print("warning: the mirror's source blobs could not be fetched in "
                  "one pack%s; reading them one at a time"
                  % (": " + detail if detail else ""), file=sys.stderr)
            return
        try:
            with open(self.marker, "w", encoding="utf-8") as fh:
                fh.write(self.wanted + "\n")
        except OSError:
            pass


def start_blob_warm(chromium, ref):
    """Start the one-pack fetch; an unstarted `BlobWarm` when it is not needed.

    A read of a blob the mirror has never fetched is a whole server round trip
    of its own, and a damaged checkout has thousands of files to read, which
    is where a repair pass's hour went. One filtered fetch asks for the pinned
    tree's smaller blobs at once, and the marker keeps a later stage -- or the
    run that restores the cached mirror -- from asking a second time. A mirror
    that already holds every blob (a full clone) is left alone, and so is one
    that is not a mirror at all.
    """
    if not chromium or not ref or not promisor_mirror(chromium):
        return BlobWarm()
    directory = git_dir(chromium)
    if not directory:
        return BlobWarm()
    marker = os.path.join(directory, WARM_MARKER)
    wanted = "%s %s" % (ref, WARM_BLOB_LIMIT)
    try:
        with open(marker, encoding="utf-8") as fh:
            if fh.read().strip() == wanted:
                return BlobWarm()
    except OSError:
        pass
    command = ["git", "-C", chromium, "fetch", "--quiet", "--no-tags",
               "--refetch", "--depth", "1",
               "--filter=blob:limit=" + WARM_BLOB_LIMIT, "origin", ref]
    try:
        return BlobWarm(subprocess.Popen(command, stdout=subprocess.DEVNULL,
                                        stderr=subprocess.PIPE),
                        marker, wanted)
    except OSError as error:
        print("warning: cannot fetch the mirror's source blobs in one pack "
              "(%s); reading them one at a time" % error, file=sys.stderr)
        return BlobWarm()
