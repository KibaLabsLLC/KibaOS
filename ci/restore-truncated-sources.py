#!/usr/bin/env python3
"""Report and restore source files a bad checkout left truncated.

The build tree is a DEPS-synced Lumen checkout with the patch series applied on
top, so "a file differs from git" has three meanings and only one of them is
damage:

  * The patch series touched it. `git apply --index` stages those, so the
    path appears in patches/SERIES and is skipped.
  * The source pruner removed it. A missing file is a decision, not damage,
    so deletions are counted and left alone.
  * Something truncated it. A tracked file that still exists, is modified,
    and that neither the patch series nor the pruner accounts for is damage:
    a truncated cache restore, an interrupted copy, a stubbed vendored file.
    That is what this tool restores, from the file's own checkout.

A truncated file does not announce itself at the point of damage. It surfaces
much later as a compile error with missing declarations, which is how
`absl/base/internal/cycleclock.h` and `cycleclock.cc` failed after casts.cc
compiled: their own `#include` lines and declarations were gone, while
`config.h` reached the working TUs. Checking every checkout after a sync is
cheaper than reading a compiler log for the cause.

A copy interrupted at zero bytes, or a dependency tree that is not a git
checkout at all (an extracted archive, a cipd or GCS dependency), is worse: the
file is still there, git has nothing to say about it, and it defines nothing.
That reads as a header that includes fine and declares nothing -- the first
abseil TU then fails on `ABSL_NAMESPACE_BEGIN`, `ABSL_INTERNAL_ATOMIC_HOOK_ATTRIBUTES`
and `absl_nonnull` at once because the headers that define them are empty.
So empty headers and sources are reported too: git cannot restore those, and
re-syncing the dependency is what does. An empty file its own checkout tracks
and reports unchanged is the one exception: it is what HEAD holds (a test
fixture, an umbrella header, a source an upstream commit made empty), so it is
content rather than damage and is neither reported nor counted. Reporting it
would make every run fail in a tree that has nothing wrong with it, which is
what an empty test fixture in the tree's own history did.

--restore-dir takes one named directory and restores it whole from HEAD,
deletions included. That is what a vendored subtree the build needs in full
needs (third_party/abseil-cpp is the one): a header that is gone there is
damage, not the pruner's decision, and an emptied one fails much later as an
undefined macro. Only the files that are really damaged are restored, so a
patched tree's series hunks stay where they are and nothing is reported on a
clean build; a series-owned file that is itself gone or empty is brought back
by resetting the directory and re-applying the series.

Paths the series patches are recognised by their path in the tree, not by their
path inside a checkout: the series names `third_party/abseil-cpp/...` while a
nested dependency checkout reports `absl/base/BUILD.gn`, and comparing the two
would read every patched file in every dependency as damage and restore it over
the patch before the build.

Nothing under chrome/ is ever restored. Lumen is the Ash and Aura shell with
browser behaviour delegated away, so the browser subtree is pruned on purpose;
a damaged file that happens to sit there is reported and left alone.

The patch series is required for the same reason: without it every file the
series edits reads as damage, and restoring those would revert the tree to
upstream. The tool refuses to run until it finds SERIES, or --no-patches says
the tree legitimately has none.

Checkouts are the tree itself plus every DEPS dependency checkout nested inside
it, since each carries its own .git and can be truncated independently.

--skip-gn leaves GN files alone. They belong to ci/repair-pruned-gn.py, which
reads them, and its repair needs upstream content: a run with a mirror repairs
a GN file and a later run without one restores it from HEAD, which holds the
import's broken copy, and cannot repeat the repair. So a caller with no mirror
passes --skip-gn and lets the GN tool report what it cannot align instead of
reverting a repair to damage.

The check is one git process a checkout, not one a file. A bad sync damages
thousands of files at once, and asking git about each of them on its own was
thousands of process starts and thousands of index reads to undo one mistake:
the answer comes back in one `git status` per checkout, the restores go back
through one `git checkout` per checkout by the pathspec file git reads from
stdin, and the checkouts themselves are asked at once because they are
independent reads.

The check is quiet while it works. A bad sync damages thousands of files at
once, so naming every one of them is the shape of the problem rather than
something anybody reads: the error that matters scrolls out of reach. A
terminal therefore gets a spinner while the walk runs and an ASCII bar while
the files are restored, and the damaged paths are named as a sample. A
redirect gets the sample and the summary with no animation, because a
carriage return redrawn into a file bakes every frame into one long line.

Report only unless --apply is given: the build tree is expensive to recreate,
so the list is printed first and nothing is written before it is read.
"""
import argparse
import os
import stat
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

SKIP_DIRS = {".git", "out", "node_modules", ".cipd", ".cipd_bin",
             "__pycache__", ".git_cache"}
MAX_DEPTH = 8
# How many checkouts are asked at once, and how many paths go to one git
# process. One is the default: asking eight at once measured 0.12s against
# 0.06s over eight checkouts, and each of those answers is a git holding a
# whole checkout's index, which is a bad trade to make by default on a machine
# that is also building Chromium. --jobs raises it where the memory is there.
DEFAULT_JOBS = 1
# Argument bytes one git call is given, well under the kernel's argv limit.
ARG_BUDGET = 128 * 1024
# Paths one restore names. A bad sync can damage hundreds of thousands of
# files, and a single checkout of that many pathspecs is one git that cannot
# report what it is doing until it is done.
RESTORE_CHUNK = 2_000
# Seconds one git answer may take. A checkout on a mount that has stopped
# answering fails the check with a line in the log instead of holding the
# build for an afternoon; a real answer takes a second or two.
GIT_TIMEOUT = 600
# The calls that did not answer, so a check that could not finish is never
# reported as a tree that is fine.
TIMED_OUT = []
# How often a redirected stream hears where the check is up to. A terminal
# redraws its one line; a build log can only append.
NOTE_EVERY = 30
PREFIX = "==> source-check: "
# Source files are never meant to be empty, so one that is has been emptied.
HOLLOW_EXTS = {".h", ".hh", ".hpp", ".hxx", ".inc", ".cc", ".cpp", ".c",
               ".mm"}
HOLLOW_SHOWN = 40
# How many damaged paths a run names before counting the rest. The count is
# what the reader acts on; a list longer than a screen is not read at all.
DAMAGE_SHOWN = 10
BAR_WIDTH = 34
# npm's spinner in the ASCII it falls back to where braille is not drawn,
# which is also the console this runs on most often.
SPINNER = "|/-\\"
SPIN_LIMIT = 56


class Progress:
    """The one line the check draws while it works, and nothing in a log.

    A terminal gets the animation and the summary; a redirected stream gets
    the summary only. Either way the tool says the same thing at the end, so
    a build log still holds the count, the sample of paths and the failures.
    """

    def __init__(self, stream=None):
        self.stream = stream if stream is not None else sys.stdout
        self.live = self.stream.isatty()
        self.width = 0
        self.frame = 0
        self.since = time.monotonic()
        self.noted = self.since

    def spin(self, text):
        if not self.live:
            self._note(text)
            return
        self.frame += 1
        self._draw("%s %s (%ds)"
                   % (SPINNER[(self.frame - 1) % len(SPINNER)],
                      text[:SPIN_LIMIT], time.monotonic() - self.since))

    def bar(self, done, total, text):
        if not self.live:
            self._note("%s: %d/%d" % (text, done, total))
            return
        filled = 0 if not total else BAR_WIDTH * done // total
        self._draw("[%s%s] %d/%d %s"
                   % ("#" * filled, "-" * (BAR_WIDTH - filled), done, total,
                      text))

    def _note(self, text):
        """A plain line every so often, so a redirected log can be read.

        A terminal gets the redrawn line and a log gets nothing else, which is
        how a stage that is working through a big tree looked exactly like a
        stage that had stopped: a build log can only append, so this appends
        one line every NOTE_EVERY seconds saying which phase the check is in
        and how far it has got.
        """
        now = time.monotonic()
        if now - self.noted < NOTE_EVERY:
            return
        self.noted = now
        print(PREFIX + text, flush=True)

    def _draw(self, line):
        full = PREFIX + line
        pad = " " * max(0, self.width - len(full))
        self.stream.write("\r" + full + pad)
        self.stream.flush()
        self.width = len(full)

    def done(self, text=None):
        """Clear the line, then say the one line that stays in the log."""
        if self.live and self.width:
            self.stream.write("\r" + " " * self.width + "\r")
            self.stream.flush()
            self.width = 0
        if text is not None:
            print(PREFIX + text, flush=True)


def run(args, timeout=None, **kwargs):
    """One git call, bounded. A call that does not answer is a failure.

    Everything long in this tool is bounded, and a git process is the one
    thing here that can wait on something outside the tree (a mount, a lock),
    so it is bounded too: the answer becomes an error the report names rather
    than a build that sits in the same place all afternoon.
    """
    limit = GIT_TIMEOUT if timeout is None else timeout
    try:
        return subprocess.run(args, capture_output=True, timeout=limit,
                              **kwargs)
    except subprocess.TimeoutExpired:
        shown = " ".join(args[:6])
        TIMED_OUT.append(shown)
        print(PREFIX + "git did not answer in %d s: %s" % (limit, shown),
              file=sys.stderr)
        return subprocess.CompletedProcess(args, 124, b"", b"timed out")


def walk_tree(root, max_depth, skip_top=()):
    """(rel_dir, directory, entries) for every directory, one scandir each.

    Both questions this tool asks of the tree -- where the checkouts are, and
    which source files hold nothing -- are about the same entries under the
    same skip rules, so they share one walk. An entry's type comes back with
    the listing and its size with one `stat`, which is what makes the second
    question a stat a file rather than a walk plus islink, isfile and getsize.
    """
    root = os.path.abspath(root)
    stack = [(root, "", 0)]
    while stack:
        directory, rel_dir, depth = stack.pop()
        try:
            with os.scandir(directory) as listing:
                entries = list(listing)
        except OSError:
            continue
        # The path relative to the root is carried down rather than worked out
        # per directory: `os.path.relpath` and the two `abspath`s inside it
        # cost more than listing the directory did.
        yield rel_dir, directory, entries
        if depth >= max_depth:
            continue
        for entry in entries:
            name = entry.name
            if name in SKIP_DIRS or name.startswith("."):
                continue
            if depth == 0 and name in skip_top:
                continue
            try:
                if not entry.is_dir(follow_symlinks=False):
                    continue
            except OSError:
                continue
            stack.append((entry.path,
                          rel_dir + "/" + name if rel_dir else name,
                          depth + 1))


def find_checkouts(root, max_depth):
    """Every directory at or below root that carries its own .git."""
    found = [directory for _rel, directory, entries in walk_tree(root, max_depth)
             if any(entry.name == ".git" for entry in entries)]
    return sorted(found, key=lambda d: (d.count(os.sep), d))


def status_entries(checkout, pathspec=None):
    """(xy, path) pairs for tracked paths that differ from HEAD."""
    args = ["git", "-C", checkout, "-c", "core.quotePath=false", "status",
            "--porcelain", "-z", "--untracked-files=no"]
    if pathspec:
        args += ["--", pathspec]
    proc = run(args)
    if proc.returncode != 0:
        return None
    fields = proc.stdout.split(b"\0")
    entries = []
    i = 0
    while i < len(fields):
        record = fields[i]
        i += 1
        if len(record) < 4:
            continue
        xy = record[:2].decode("utf-8", "replace")
        path = record[3:].decode("utf-8", "replace")
        # With -z, a rename or copy is followed by its original path as the
        # next NUL terminated field, which belongs to this entry.
        if "R" in xy or "C" in xy:
            i += 1
        entries.append((xy, path))
    return entries


def patch_paths(patch_dir):
    """Paths the patch series edits, so their modifications are expected."""
    touched = set()
    for path in series_patch_files(patch_dir):
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if line.startswith("+++ b/") or line.startswith("--- a/"):
                    rel = line[6:].split("\t")[0].strip()
                    if rel and rel != "/dev/null":
                        touched.add(rel)
    return touched


def series_patch_files(patch_dir):
    """The series' patch files, in the order they are applied."""
    if not patch_dir or not os.path.isdir(patch_dir):
        return []
    names = []
    series = os.path.join(patch_dir, "SERIES")
    if os.path.isfile(series):
        with open(series, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if line and not line.startswith("#"):
                    names.append(line)
    if not names:
        names = sorted(n for n in os.listdir(patch_dir) if n.endswith(".patch"))
    return [os.path.join(patch_dir, name) for name in names
            if os.path.isfile(os.path.join(patch_dir, name))]


def patch_touches(path, prefix):
    """True when the patch edits a file at or below prefix."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if line.startswith("+++ b/") or line.startswith("--- a/"):
                rel = line[6:].split("\t")[0].strip()
                if rel == prefix or rel.startswith(prefix + "/"):
                    return True
    return False


def under_chrome(rel):
    parts = rel.split("/")
    return bool(parts) and parts[0] == "chrome"


def status_all(checkouts, jobs):
    """(checkout, status entries) for each checkout, asked in parallel.

    Each answer is one git process over a checkout's whole index, and the
    checkouts do not depend on each other, so they run at once: the waits
    overlap and the machine's cores do the reading. The answers come back in
    the order the walk found them, because the report is.
    """
    if jobs <= 1 or len(checkouts) <= 1:
        for checkout in checkouts:
            yield checkout, status_entries(checkout)
        return
    with ThreadPoolExecutor(max_workers=min(jobs, len(checkouts))) as pool:
        for checkout, entries in zip(checkouts,
                                     pool.map(status_entries, checkouts)):
            yield checkout, entries


def hollow_sources(tree, max_depth, progress=None):
    """Source files that exist and hold nothing, as paths in the tree."""
    root = os.path.abspath(tree)
    hollow = []
    for walked, (rel_dir, _directory, entries) in enumerate(
            walk_tree(root, max_depth, skip_top=("chrome",)), 1):
        if progress is not None and walked % 512 == 0:
            progress.spin("walking %d folder(s) for empty sources: %d found"
                          % (walked, len(hollow)))
        for entry in entries:
            name = entry.name
            if os.path.splitext(name)[1] not in HOLLOW_EXTS:
                continue
            try:
                if entry.is_symlink():
                    continue
                found = entry.stat(follow_symlinks=False)
            except OSError:
                continue
            if not stat.S_ISREG(found.st_mode) or found.st_size:
                continue
            hollow.append(name if rel_dir == "." else
                          os.path.join(rel_dir, name))
    return sorted(hollow)


def batches(paths, budget):
    """Chunks of paths whose combined length stays under `budget` bytes."""
    chunk, size = [], 0
    for path in paths:
        length = len(path) + 1
        if chunk and size + length > budget:
            yield chunk
            chunk, size = [], 0
        chunk.append(path)
        size += length
    if chunk:
        yield chunk


def untracked_in(checkout, rels):
    """The rels this checkout reports as untracked, or None if git failed.

    `git ls-files --others` answers for a whole batch of paths, which is what
    this used to ask a hundred at a time with a `git status`: a status reads
    the index and compares every path it is told about, so a tree with
    thousands of empty files paid for an index read per hundred of them. The
    two ask the same question -- ignored files are left out by
    --exclude-standard, as status leaves them out of its answer.
    """
    untracked = set()
    for chunk in batches(rels, ARG_BUDGET):
        proc = run(["git", "-C", checkout, "-c", "core.quotePath=false",
                    "ls-files", "-z", "--others", "--exclude-standard",
                    "--"] + chunk)
        if proc.returncode != 0:
            return None
        for record in proc.stdout.split(b"\0"):
            if record:
                untracked.add(record.decode("utf-8", "replace"))
    return untracked


def unaccounted_hollow(tree, hollow, checkouts):
    """Hollow files no checkout can explain, in the order they were found.

    A file an enclosing checkout tracks and reports unchanged is what HEAD
    holds, so it is content: nothing is damaged and nothing can be restored.
    A file git does not track, or one outside every checkout (an extracted
    archive, a cipd or GCS dependency), is the damage class this report is
    for, and re-syncing is what fixes it.
    """
    ordered = sorted(checkouts, key=lambda d: -len(os.path.abspath(d)))
    by_checkout, outside = {}, []
    for shown in hollow:
        full = os.path.abspath(os.path.join(tree, shown))
        for checkout in ordered:
            if full.startswith(os.path.abspath(checkout) + os.sep):
                by_checkout.setdefault(checkout, []).append(
                    (shown, os.path.relpath(full, checkout)))
                break
        else:
            outside.append(shown)
    unexplained = set(outside)
    for checkout, items in by_checkout.items():
        found = untracked_in(checkout, [rel for _, rel in items])
        if found is None:
            unexplained.update(shown for shown, _ in items)
        else:
            unexplained.update(shown for shown, rel in items if rel in found)
    return [shown for shown in hollow if shown in unexplained]


def scan(tree, patched, max_depth, skip_gn=False, progress=None, jobs=1):
    """Classify what differs from HEAD in every checkout under the tree."""
    damaged, pruned, chrome, patched_hits, added, other = [], 0, [], [], 0, []
    gn_owned = []
    checkouts = find_checkouts(tree, max_depth)
    if not checkouts:
        return None
    root = os.path.abspath(tree)
    for number, (checkout, entries) in enumerate(
            status_all(checkouts, jobs), 1):
        if progress is not None:
            shown = os.path.relpath(os.path.abspath(checkout), root)
            progress.spin("checking %d/%d checkouts: %s"
                          % (number, len(checkouts), shown))
        if entries is None:
            other.append("could not read this checkout (a git that failed or "
                         "did not answer is named above): %s" % checkout)
            continue
        for xy, rel in entries:
            shown = rel if os.path.abspath(checkout) == os.path.abspath(tree) \
                else os.path.relpath(os.path.join(checkout, rel), tree)
            if under_chrome(shown) or under_chrome(rel):
                # Never restored: the browser subtree is pruned on purpose.
                chrome.append(shown)
                continue
            if "D" in xy:
                pruned += 1
                continue
            if "A" in xy:
                added += 1
                continue
            # shown is the path in the tree, which is what the series names.
            # rel is the path inside this checkout, which differs for every
            # nested DEPS dependency; comparing that would read the series'
            # own hunks there as damage and restore them away.
            if shown in patched or rel in patched:
                patched_hits.append(shown)
                continue
            if skip_gn and rel.rsplit(".", 1)[-1] in ("gn", "gni"):
                gn_owned.append(shown)
                continue
            full = os.path.join(checkout, rel)
            if not os.path.isfile(full):
                other.append("differs but is not a regular file: %s" % shown)
                continue
            damaged.append((checkout, rel, shown))
    return (checkouts, damaged, pruned, chrome, patched_hits, added, other,
            gn_owned)


def restore(checkout, rel, timeout=None):
    proc = run(["git", "-C", checkout, "checkout", "HEAD", "--", rel],
               timeout=timeout)
    return proc.returncode == 0, proc.stderr.decode("utf-8", "replace").strip()


def restore_all(checkout, rels, timeout=None):
    """Restore many paths from HEAD in one git process; (ok, error).

    A bad sync damages thousands of files at once, and this used to spawn a
    `git checkout` for each of them: thousands of processes and thousands of
    index reads to undo one mistake. The paths go through a single checkout by
    the pathspec file git reads from stdin, so their number and their length
    are not the kernel's limit any more.
    """
    data = b"\0".join(rel.encode("utf-8", "surrogateescape") for rel in rels)
    proc = run(["git", "-C", checkout, "checkout", "HEAD",
                "--pathspec-from-file=-", "--pathspec-file-nul"],
               timeout=timeout, input=data + b"\0")
    return proc.returncode == 0, proc.stderr.decode("utf-8", "replace").strip()


def describe(tree, xy, path):
    if "D" in xy:
        return "missing"
    try:
        if os.path.getsize(os.path.join(tree, path)) == 0:
            return "empty"
    except OSError:
        pass
    return "differs from HEAD"


def series_damaged(tree, xy, path):
    """A file the series edits is only damage when it is gone or empty.

    Anything else is the series doing its job: the patch content is what the
    file should hold, so a patched tree has nothing to report here.
    """
    if "D" in xy:
        return True
    try:
        return os.path.getsize(os.path.join(tree, path)) == 0
    except OSError:
        return True


def restore_directory(tree, patch_dir, rel_dir, apply_restore, no_patches):
    """Restore one directory from HEAD, deletions included.

    The scan above leaves deletions alone because a missing file is usually
    the pruner's decision. A named directory is the other case: it is a
    subtree the build needs whole, so a file that is gone there is damage
    like an emptied one.

    The series' own files are not damage just for differing from HEAD, or
    every build would report and rewrite them. Only the files that are really
    damaged are restored, which leaves the series' hunks in place; when a
    series-owned file is itself gone or empty the directory is reset and the
    series re-applied, because that content can only come back that way.
    Files outside the directory and untracked files inside it are left alone.
    """
    if not rel_dir or os.path.isabs(rel_dir) or ".." in rel_dir.split("/"):
        print("error: --restore-dir needs a relative path inside the tree",
              file=sys.stderr)
        return 2
    rel_dir = rel_dir.strip("/")
    if run(["git", "-C", tree, "rev-parse", "--git-dir"]).returncode != 0:
        print("error: %s is not a git checkout" % tree, file=sys.stderr)
        return 2
    if run(["git", "-C", tree, "cat-file", "-e",
            "HEAD:%s" % rel_dir]).returncode != 0:
        print(PREFIX + "%s is not in HEAD; nothing to restore" % rel_dir)
        return 0

    patched = patch_paths(patch_dir)
    if not patched and not no_patches:
        print("error: no patch series found at %s, refusing to restore %s: the "
              "series' hunks under it would be reverted. Pass --patches DIR, "
              "or --no-patches for a tree that carries no series."
              % (patch_dir, rel_dir), file=sys.stderr)
        return 2

    entries = status_entries(tree, rel_dir)
    if entries is None:
        print("error: git status failed under %s" % rel_dir, file=sys.stderr)
        return 2
    damaged = [(xy, path) for xy, path in entries
               if "A" not in xy
               and (path not in patched or series_damaged(tree, xy, path))]

    if not damaged:
        print(PREFIX + "no damage under %s" % rel_dir)
        return 0
    for xy, path in damaged:
        print(PREFIX + "would restore: %s (%s)"
              % (path, describe(tree, xy, path)))
    if not apply_restore:
        print(PREFIX + "report only; rerun with --apply to restore %s from "
                      "HEAD" % rel_dir)
        return 1

    # A series-owned file that is gone or empty cannot be patched back: its
    # hunk has no context left. Reset the directory and re-apply the series.
    reapplied = 0
    if any(path in patched for xy, path in damaged):
        proc = run(["git", "-C", tree, "checkout", "HEAD", "--", rel_dir])
        if proc.returncode != 0:
            print("error: git checkout HEAD -- %s failed: %s"
                  % (rel_dir, proc.stderr.decode("utf-8", "replace").strip()),
                  file=sys.stderr)
            return 1
        print(PREFIX + "%s reset from HEAD; re-applying the series" % rel_dir)
        for patch in series_patch_files(patch_dir):
            if not patch_touches(patch, rel_dir):
                continue
            proc = run(["git", "-C", tree, "apply",
                        "--include=%s/*" % rel_dir, "--whitespace=error-all",
                        patch])
            if proc.returncode != 0:
                print("error: could not re-apply %s under %s: %s"
                      % (os.path.basename(patch), rel_dir,
                         proc.stderr.decode("utf-8", "replace").strip()),
                      file=sys.stderr)
                return 1
            reapplied += 1
            print(PREFIX + "re-applied %s" % os.path.basename(patch))
    else:
        paths = [path for xy, path in damaged]
        proc = run(["git", "-C", tree, "checkout", "HEAD", "--"] + paths)
        if proc.returncode != 0:
            print("error: git checkout HEAD failed under %s: %s"
                  % (rel_dir, proc.stderr.decode("utf-8", "replace").strip()),
                  file=sys.stderr)
            return 1
        print(PREFIX + "restored %d file(s) under %s from HEAD"
              % (len(paths), rel_dir))

    leftovers = [(xy, path) for xy, path in (status_entries(tree, rel_dir) or [])
                 if path not in patched]
    if leftovers:
        for xy, path in leftovers:
            print(PREFIX + "still differs after restore: %s" % path)
        return 1
    print(PREFIX + "%s restored from HEAD%s"
          % (rel_dir,
             " and %d series patch(es) re-applied" % reapplied
             if reapplied else ""))
    return 0


def main():
    # Every git call is bounded by this one number, including the ones that
    # take no argument of their own.
    global GIT_TIMEOUT
    ap = argparse.ArgumentParser(
        description="Report truncated source files in the synced build tree "
                    "and restore them from their own checkout")
    ap.add_argument("--tree", default=".",
                    help="synced and patched source root (default: .)")
    ap.add_argument("--patches",
                    help="patch series directory (default: <this repo>/patches)")
    ap.add_argument("--apply", action="store_true",
                    help="restore the damaged files instead of only listing them")
    ap.add_argument("--max-depth", type=int, default=MAX_DEPTH,
                    help="how deep to look for dependency checkouts (%d)"
                         % MAX_DEPTH)
    ap.add_argument("--quiet-chrome", action="store_true",
                    help="do not list modified files under chrome/")
    ap.add_argument("--no-patches", action="store_true",
                    help="the tree carries no patch series, so every "
                         "modified file is damage")
    ap.add_argument("--restore-dir", metavar="PATH",
                    help="restore every tracked file under this tree-relative "
                         "directory from HEAD, deletions included, then "
                         "re-apply the series' hunks under it (reports unless "
                         "--apply is given)")
    ap.add_argument("--skip-gn", action="store_true",
                    help="never restore GN files from HEAD: "
                         "ci/repair-pruned-gn.py reads them, and without a "
                         "mirror a restore here would undo a repair that can "
                         "only be repeated from upstream")
    ap.add_argument("--jobs", type=int, default=DEFAULT_JOBS,
                    help="how many checkouts to ask at once, each one a git "
                         "holding a whole checkout's index (default: %d)"
                         % DEFAULT_JOBS)
    ap.add_argument("--git-timeout", type=int, default=GIT_TIMEOUT,
                    metavar="SECONDS",
                    help="seconds one git answer may take before the check "
                         "fails instead of waiting (default: %d)" % GIT_TIMEOUT)
    args = ap.parse_args()
    GIT_TIMEOUT = args.git_timeout
    if args.jobs < 1:
        print("error: --jobs must be at least 1", file=sys.stderr)
        return 2
    if args.git_timeout < 1:
        print("error: --git-timeout must be at least 1 second",
              file=sys.stderr)
        return 2

    tree = os.path.abspath(args.tree)
    if not os.path.isdir(tree):
        print("error: no such tree: %s" % tree, file=sys.stderr)
        return 2
    patches = args.patches
    if not patches:
        here = os.path.dirname(os.path.abspath(__file__))
        patches = os.path.join(os.path.dirname(here), "patches")
    if args.restore_dir:
        return restore_directory(tree, patches, args.restore_dir, args.apply,
                                 args.no_patches)
    patched = patch_paths(patches)
    if not patched and not args.no_patches:
        # Without the series every file it edits reads as damage, and --apply
        # would revert the tree to Lumen's upstream state. Refuse instead of
        # guessing: a wrong answer here costs a full rebuild and the patches.
        print("error: no patch series found at %s, refusing to run: every "
              "file the series edits would look damaged. Pass --patches DIR, "
              "or --no-patches for a tree that carries no series." % patches,
              file=sys.stderr)
        return 2

    progress = Progress()
    scanned = scan(tree, patched, args.max_depth, args.skip_gn, progress,
                   args.jobs)
    progress.done()
    if scanned is None:
        print(PREFIX + "no git checkouts under %s, nothing to check" % tree,
              file=sys.stderr)
        return 1
    (checkouts, damaged, pruned, chrome, patched_hits, added, other,
     gn_owned) = scanned

    print(PREFIX + "%d checkout(s), %d damaged, %d patched, %d pruned, "
          "%d added, %d under chrome/"
          % (len(checkouts), len(damaged), len(patched_hits), pruned, added,
             len(chrome)))
    if gn_owned:
        print(PREFIX + "%d GN file(s) left to ci/repair-pruned-gn.py, which "
                       "reads them" % len(gn_owned))

    if chrome and not args.quiet_chrome:
        for shown in chrome:
            print(PREFIX + "under chrome/, never restored: %s" % shown)
    for line in other:
        print(PREFIX + line)
    for _, _, shown in damaged[:DAMAGE_SHOWN]:
        print(PREFIX + "damaged: %s" % shown)
    if len(damaged) > DAMAGE_SHOWN:
        print(PREFIX + "... and %d more damaged file(s)"
              % (len(damaged) - DAMAGE_SHOWN))

    def report_hollow():
        """Name empty sources, which git cannot restore, after any restore."""
        hollow = hollow_sources(tree, args.max_depth, progress)
        progress.done()
        hollow = unaccounted_hollow(tree, hollow, checkouts)
        for shown in hollow[:HOLLOW_SHOWN]:
            print(PREFIX + "hollow (empty, defines nothing): %s" % shown)
        if len(hollow) > HOLLOW_SHOWN:
            print(PREFIX + "... and %d more hollow file(s)"
                  % (len(hollow) - HOLLOW_SHOWN))
        if hollow:
            print(PREFIX + "%d empty source file(s) no checkout accounts for: a "
                           "header that is there and declares nothing fails "
                           "its first user with undeclared names. Nothing here "
                           "can restore them; re-sync the dependency "
                           "(ci/resolve-deps.py --root %s) and check free "
                           "space on the build disk" % (len(hollow), tree))
        return hollow

    if not damaged:
        hollow = report_hollow()
        if other:
            return 1
        if hollow:
            return 1
        if chrome:
            print(PREFIX + "nothing restorable; %d damaged file(s) under "
                           "chrome/ belong to the pruned subtree and stay as "
                           "they are" % len(chrome))
        else:
            print(PREFIX + "every tracked file still holds what its checkout "
                           "says")
        return 0
    if not args.apply:
        report_hollow()
        print(PREFIX + "report only; rerun with --apply to restore these "
                       "from their own checkout")
        return 1

    failed = 0
    by_checkout = {}
    for checkout, rel, shown in damaged:
        by_checkout.setdefault(checkout, []).append((rel, shown))
    restored = 0
    for checkout, items in by_checkout.items():
        for start in range(0, len(items), RESTORE_CHUNK):
            batch = items[start:start + RESTORE_CHUNK]
            ok, _error = restore_all(checkout, [rel for rel, _shown in batch],
                                     args.git_timeout)
            if ok:
                restored += len(batch)
                progress.bar(restored, len(damaged), "restoring")
                continue
            # One path the checkout refuses refuses the batch, so the batch is
            # retried a file at a time and the failure is named rather than
            # the whole of it.
            for rel, shown in batch:
                ok, err = restore(checkout, rel, args.git_timeout)
                if ok:
                    restored += 1
                    progress.bar(restored, len(damaged), "restoring")
                else:
                    failed += 1
                    progress.done()
                    print(PREFIX + "could not restore %s: %s" % (shown, err),
                          file=sys.stderr)
    if failed:
        progress.done()
        print(PREFIX + "%d file(s) could not be restored" % failed,
              file=sys.stderr)
        return 1
    progress.done("restored %d file(s)" % len(damaged))
    if report_hollow():
        return 1
    return 0


if __name__ == "__main__":
    # A git that did not answer means part of the tree was not checked, and an
    # exit of zero would say it was.
    code = main()
    sys.exit(1 if TIMED_OUT and not code else code)
