#!/usr/bin/env python3
"""Put back the includes Lumen's source import removed.

`third_party/abseil-cpp` in the Lumen tree is not the copy Chromium builds.
The import behind the tree ("Source batch 1/3", 2026-11-25) dropped every
`#include "absl/..."` line from the vendored abseil sources. The files are
still there and still hold their licence, their system includes, their blank
lines and their code; they no longer include the abseil headers they use.
Abseil's headers are not self-contained by accident, so the first translation
unit that reaches a stripped one fails on `ABSL_NAMESPACE_BEGIN`,
`ABSL_HAVE_ATTRIBUTE` and `absl::call_once` at once, with the compiler
pointing at a file that looks perfectly intact:

  ../../third_party/abseil-cpp/absl/base/internal/thread_identity.cc:31:1:
  error: unknown type name 'ABSL_NAMESPACE_BEGIN'

Lumen is restoring those lines a dependency closure at a time (absl's
spinlock includes were one such commit), which is why the failure moves from
header to header as a build gets further: cycleclock, then spinlock, then
thread_identity, sysinfo and cpu_detect.

"Source batch 2/3" did the same to `third_party/protobuf`: every quoted
include line is gone, the rest of each file is where it was. That strips
both the protobuf headers a file needs and the absl ones underneath them, so
the first protobuf TU fails on its own types:

  ../../third_party/protobuf/src/google/protobuf/any_lite.cc:25:24:
  error: use of undeclared identifier 'absl'

The same import took the quoted include lines out of `build/` and `base/`, which
are not vendored dependencies and so had nobody to restore them: 13 files and
28 lines under `build/`, including the Rust allocator's `buildflags.h` include
-- without it `BUILDFLAG(RUST_ALLOCATOR_USES_PARTITION_ALLOC)` is undefined and
the allocator's translation unit does not compile -- and 745 files with 2,564
lines under `base/` (1,842 of them partition_alloc's, which already had a
manifest), where the first `DCHECK` header reached fails on a buildflag of its
own.

Each manifest names one directory of the tree, the include lines that
directory lost, and every block with the two lines it sat between. One run
restores them all. Restoring a block where it was is what makes the result
exact, and being exact is the point:

  * `absl/numeric/int128.h` includes `int128_have_intrinsic.inc` inside the
    `#if` that decides the class's representation, and that `.inc` supplies
    the class body. A block put at the top of the header defines the name
    before the namespace exists.
  * The blank lines around an include block are part of it. A block inserted
    one line off still compiles, and leaves every later build comparing a
    tree that no longer matches Chromium's copy for no reason at all.

Because the import removed whole blocks between two surviving lines, a block
can go back with no judgement at all: `--generate` records the line above it,
the line below it, and which occurrence of that pair the block belongs to,
and the restore looks for exactly that pair. The occurrence is counted in the
tree as the repair finds it, not in the baseline: taking an include out from
between two blank lines leaves those blank lines adjacent, so the pair the
block sits between can occur more often in the damaged file than in the copy
it came from, and counting in the baseline would send the block to the wrong
one. Nothing is inferred from the text of the includes, so a file Lumen has
already restored itself is left as it is, and a second run has nothing to do.

When the pair is gone -- Lumen restored part of the block, or edited around
it -- the tool takes the first rule that applies, in this fixed order:

  1. Every line of the block is already in the file, in order: nothing to do.
     This is what a repaired file looks like, so a second run writes nothing.
  2. The pair is there: the block goes between it, exactly as recorded.
  3. The pair's last occurrence after the previous block: the missing lines
     go there.
  4. The block opened the file: it goes at the top.
  5. The line above the block is there: the missing lines go right after it.
  6. There is no such rule: the block is named and the run fails.

That order is the whole "choice system": the same tree always produces the
same tree, nothing is skipped silently, and a block that cannot be placed
stops the build with its name instead of leaving a header that compiles
wrong. Applying is verified rather than assumed: each written file is read
back, the restore is run over it again and must find nothing, and every
include the manifest names for it must be present.

`--exclude-dir` keeps a subtree out of a manifest when another manifest
already owns it: `base/` lost its includes too, but
`base/allocator/partition_allocator/src/partition_alloc` is
`partition-alloc-includes.json`'s, so that directory is listed once and the
two repairs cannot disagree. The exclusion is written into the manifest, so
the reason for a subtree that is not there stays with the file that omits it.

`--generate` rebuilds one manifest from two trees, deterministically, so it
is never hand-edited: pass Chromium's copy of the directory as the baseline
and Lumen's as the tree. Only the include lines the manifest's pattern names
are recorded, which is what keeps the revision Lumen carries (Chromium's
copy minus these blocks, plus a few unrelated deltas) out of the repair:
anything else the import took with them is a difference between the two
trees, not damage, and stays gone.

`--sweep` is the same repair without a manifest: pointed at a chromium mirror
and the ref it carries, it walks every source file in the tree and compares it
with the mirror's copy, so every directory and subdirectory is repaired rather
than the ones a manifest happens to name. A file whose bytes match the mirror
is skipped without a diff, one the mirror does not carry is left alone, and a
file that lost include blocks gets them back exactly where `--generate` would
have recorded them. The manifests stay for a tree built without a mirror, and
for pinning a revision the mirror has moved past.

The repair is quiet while it works. A bad import strips thousands of lines
across hundreds of files, so naming every one of them buries the error that
stops the build instead of pointing at it. A terminal gets a spinner while the
manifests are placed and an ASCII bar while the files are written, and a
report names a sample of the affected paths and counts the rest. A redirected
stream gets the sample and the summary with no animation, because a carriage
return redrawn into a file bakes every frame into one long line.

`--sweep` reads and compares in a pool of processes, one per core by default
and `--jobs` to change it. The work either side of a read is Python -- a
diff, an insert -- which holds the GIL, so threads of the same work measured
slower than doing it in one process; a process is what uses a second core,
and a task is a batch of files so the pipe is not what the run spends its
time in.

The mirror is a blobless clone, so reading a file it has never fetched is a
server round trip of its own -- measured at about a third of a second each --
and a damaged checkout has thousands of files to read. That, not the diff,
is what made a sweep of a real tree take an hour. So before comparing, the
sweep asks the mirror for the pinned tree's source-sized blobs in one
filtered fetch (`blob:limit=64k`), which arrives as a single pack while the
tree is being hashed, and records the ref it warmed beside the mirror's git
directory: a later run, and the CI job that restores the cached mirror, reads
those blobs from disk instead of asking again. A file above the limit is
still fetched the one time it is read, and a mirror that already holds every
blob (a full clone) is left alone. A file whose include lines are all still
in the tree, however much else of it Lumen changed, is skipped before the
diff: no include line was lost, so there is nothing to place.

Report unless --apply is given, like ci/restore-truncated-sources.py: the
build tree is expensive to recreate, so the list comes first.
"""
import argparse
import difflib
import hashlib
import json
import os
import re
import subprocess
import sys
import time

PREFIX = "==> imported-includes: "
MANIFEST_SUFFIX = "-includes.json"
QUOTED_INCLUDE = '^\\s*#\\s*include\\s+"'
# What --sweep reads: the sources a C/C++ include line can appear in.
SOURCE_EXTS = {".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp", ".hxx",
               ".inc", ".mm", ".m"}
SWEEP_SKIP = {".git", "out", "node_modules", ".cipd", ".cipd_bin",
              "__pycache__"}
# How many processes read the tree at once, and how many files each is handed.
# The work is Python around the read (a match, a diff, an insert), which holds
# the GIL: the same reads in threads measured slower than doing them here, so
# a second core needs a process. A chunk amortises the pipe, which is why a
# task is a batch of files rather than one. Eight processes measured faster
# than four even oversubscribed on a four-core machine (a chunk waits on the
# disk while another diffs), so a builder's spare cores are worth using; the
# cap keeps a very wide machine from opening one file per core at once.
DEFAULT_JOBS = min(8, os.cpu_count() or 1)
CHUNK = 256
# The size the warm fetch asks for in one pack: every normal source file is
# below it, so the sweep reads the mirror's side locally, and the binaries and
# generated tables above it stay lazy (there are few, and one is one read).
WARM_BLOB_LIMIT = "64k"
# Beside the mirror's git directory: the ref and limit a successful warm fetch
# brought in, so the run that restores a cached mirror does not fetch again.
WARM_MARKER = "kibaos-sweep-warm"
# How many paths a report names before counting the rest. The count is what a
# builder acts on; a list longer than a screen is not read at all.
SHOWN = 10
BAR_WIDTH = 34
# npm's spinner in the ASCII it falls back to where braille is not drawn,
# which is also the console this runs on most often.
SPINNER = "|/-\\"
SPIN_LIMIT = 56
SPIN_EVERY = 64


class Progress:
    """The one line the repair draws while it works, and nothing in a log.

    A terminal gets the animation and the summary; a redirected stream gets
    the summary only. Either way the tool says the same thing at the end, so
    a build log still holds the counts, the sample of paths and the failures.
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
            return
        self.frame += 1
        self._draw("%s %s (%ds)"
                   % (SPINNER[(self.frame - 1) % len(SPINNER)],
                      text[:SPIN_LIMIT], time.monotonic() - self.since))

    def bar(self, done, total, text):
        if not self.live:
            return
        filled = 0 if not total else BAR_WIDTH * done // total
        self._draw("[%s%s] %d/%d %s"
                   % ("#" * filled, "-" * (BAR_WIDTH - filled), done, total,
                      text[:SPIN_LIMIT]))

    def step(self, number, total, text):
        """A bar when the total is known, a spinner when it is not."""
        if total:
            self.bar(number, total, text)
        else:
            self.spin("%s %d" % (text, number))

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

    def note(self, text, every=30.0):
        """Occasionally say where a long pass is, in a log rather than on a tty.

        A terminal already has the spinner and the bar; a redirected stream,
        which is what a build log is, had nothing at all -- an hour of silence
        that could not be told from a hang. This is the same kind of line the
        GN pass writes, slow enough to stay readable.
        """
        if self.live:
            return
        now = time.monotonic()
        if now - self.noted < every:
            return
        self.noted = now
        print(PREFIX + text, flush=True)


def default_manifests():
    """Every manifest beside this script, in a stable order."""
    here = os.path.dirname(os.path.abspath(__file__))
    names = sorted(name for name in os.listdir(here)
                   if name.endswith(MANIFEST_SUFFIX))
    return [os.path.join(here, name) for name in names]


def read_lines(path):
    """The file's lines with their own line endings, so a rewrite is exact."""
    with open(path, encoding="utf-8", errors="replace", newline="") as fh:
        return fh.readlines()


def load_manifest(path):
    """The manifest's directory, include pattern and blocks, validated."""
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise ValueError("%s is not an object" % path)
    directory = data.get("directory")
    if not isinstance(directory, str) or not directory:
        raise ValueError("%s has no \"directory\"" % path)
    if os.path.isabs(directory) or ".." in directory.split("/"):
        raise ValueError("%s names a directory outside the tree: %s"
                         % (path, directory))
    pattern = data.get("include")
    if not isinstance(pattern, str) or not pattern:
        raise ValueError("%s has no \"include\" pattern" % path)
    try:
        re.compile(pattern)
    except re.error as error:
        raise ValueError("%s has an unusable include pattern: %s"
                         % (path, error))
    files = data.get("files")
    if not isinstance(files, dict):
        raise ValueError("%s has no \"files\" object" % path)
    for name, hunks in files.items():
        if not isinstance(hunks, list):
            raise ValueError("%s: %s is not a list" % (path, name))
        for hunk in hunks:
            if set(hunk) != {"after", "before", "n", "add"}:
                raise ValueError("%s: %s has a block without after, before, "
                                 "n and add" % (path, name))
            if not isinstance(hunk["n"], int) or hunk["n"] < 1:
                raise ValueError("%s: %s has a block with a bad n"
                                 % (path, name))
            if not isinstance(hunk["add"], list) or not hunk["add"]:
                raise ValueError("%s: %s has a block with no lines"
                                 % (path, name))
    return {
        "baseline": data.get("baseline", ""),
        "directory": directory,
        "include": pattern,
        "files": files,
    }


def chunks(items, size):
    """The items in lists of at most `size`, ready to hand to a worker."""
    chunk = []
    for item in items:
        chunk.append(item)
        if len(chunk) >= size:
            yield chunk
            chunk = []
    if chunk:
        yield chunk


def new_pool(jobs):
    """A process pool for the reading, or None to stay in this process.

    A builder that cannot create one still gets its repair, a chunk at a time,
    which is why this warns instead of failing.
    """
    if jobs <= 1:
        return None
    from concurrent.futures import ProcessPoolExecutor
    try:
        return ProcessPoolExecutor(max_workers=jobs)
    except (OSError, ImportError, NotImplementedError) as error:
        print("warning: no process pool (%s); reading on one process"
              % error, file=sys.stderr)
        return None


def map_chunks(function, tasks, pool):
    """`function` over the task chunks, in order, in `pool` when there is one."""
    if pool is None:
        for result in map(function, tasks):
            yield result
        return
    for result in pool.map(function, tasks):
        yield result


def occurrences(lines, after, before):
    """Indexes of the lines `after` that are followed by `before`.

    An empty `after` is the top of the file, before anything can follow it.
    An empty `before` is the end of the file, so only the last line can be the
    one above a block that closes the file.
    """
    if after == "":
        return [-1]
    found = []
    for index, line in enumerate(lines):
        if line != after:
            continue
        if before == "":
            if index == len(lines) - 1:
                found.append(index)
        elif index + 1 < len(lines) and lines[index + 1] == before:
            found.append(index)
    return found


def present_in_order(lines, wanted, start):
    """True when every line of `wanted` is at or after `start`, in order."""
    position = start
    for line in wanted:
        while position < len(lines) and lines[position] != line:
            position += 1
        if position >= len(lines):
            return False
        position += 1
    return True


def place(lines, hunks, start=0):
    """Insert each block's lines into `lines`; (inserted, unresolved).

    The rules are the ordered list in the module docstring, applied per block
    in the order the manifest records them. The same work runs for the report
    and for --apply, so what is counted is exactly what is written.
    """
    inserted = []
    unresolved = []
    cursor = start
    for hunk in hunks:
        after = hunk["after"]
        before = hunk["before"]
        add = hunk["add"]
        # 1: everything the block holds is already in the file, in order. A
        # repair leaves the file in this state, and an include that a header
        # already carries from another branch counts too: the preprocessor
        # reads a file's includes once, so a second copy changes nothing.
        if present_in_order(lines, add, cursor):
            continue
        spots = occurrences(lines, after, before)
        missing = None
        spot = None
        # 2: the occurrence of the pair the manifest records. It is counted in
        # the file as the block finds it, with the blocks before it already
        # back, so it is an index into the whole file and not into what is
        # left after the cursor.
        if len(spots) >= hunk["n"]:
            spot = spots[hunk["n"] - 1]
            if lines[spot + 1:spot + 1 + len(add)] == add:
                continue
        else:
            later = [spot for spot in spots if spot >= cursor - 1]
            # 3: that pair's last occurrence after the previous block.
            if later:
                spot = later[-1]
                missing = [line for line in add if line not in lines]
            # 4: the top of the file, which is always there.
            elif after == "":
                spot = -1
                missing = [line for line in add if line not in lines]
            else:
                # 5: the line above the block, wherever it still is.
                for index, line in enumerate(lines):
                    if index >= cursor and line == after:
                        spot = index
                        break
                if spot is None:
                    unresolved.append(describe(hunk))
                    continue
                missing = [line for line in add if line not in lines]
        if missing is None:
            missing = add
        if not missing:
            continue
        lines[spot + 1:spot + 1] = missing
        cursor = spot + len(missing)
        inserted.extend(missing)
    return inserted, unresolved


def describe(hunk):
    first = hunk["add"][0].strip()
    return "%s (after %r)" % (first, hunk["after"].strip()[:60])


def include_matcher(manifest):
    return re.compile(manifest["include"])


def includes_in(lines, include):
    return {line.strip() for line in lines if include.match(line)}


def expected_includes(hunks, include):
    return {line.strip() for hunk in hunks for line in hunk["add"]
            if include.match(line)}


def baseline_note(baseline_dir, ref, directory):
    """What the blocks were recorded against, without this machine's paths."""
    if ref:
        return ref
    proc = subprocess.run(["git", "-C", baseline_dir, "rev-parse", "HEAD"],
                          capture_output=True)
    if proc.returncode == 0:
        return "%s at %s" % (directory,
                             proc.stdout.decode("utf-8").strip()[:12])
    return "%s from an unversioned baseline" % directory


def excluded(rel, prefixes):
    """True when `rel` is `prefixes` or sits under one of them."""
    for prefix in prefixes:
        if rel == prefix or rel.startswith(prefix + "/"):
            return True
    return False


def include_multiset(lines, include):
    """{include line: how many copies of it}, for the check in `file_hunks`."""
    counts = {}
    for line in lines:
        if include.match(line):
            counts[line] = counts.get(line, 0) + 1
    return counts


def file_hunks(base_lines, tree_lines, include):
    """The blocks `tree_lines` lost from `base_lines`, and the tree they land in.

    Every run of lines the tree is missing that held an include the pattern
    names becomes one block, anchored by the unchanged lines on either side of
    the run, so the block goes back where the run was. A run that also lost
    something else records only its includes: the rest is a difference between
    the two trees (a BUILD.gn entry, a symbol list, a revision change) and
    putting it back would be a guess.

    Shared by --generate, which writes the blocks to a manifest, and --sweep,
    which applies them straight away, so both repair the same damage the same
    way and land each block in the same place.
    """
    if include_multiset(base_lines, include) == include_multiset(
            tree_lines, include):
        # Every include line the mirror has is in the tree as many times, so
        # no run the import deleted can have held one: whatever else the two
        # files disagree about, it is an edit Lumen made on purpose. Skipping
        # the diff here is exact, and it is what keeps a sweep of a whole
        # checkout from running a quadratic diff over every file the fork
        # touches for its own reasons.
        return [], list(tree_lines)
    matcher = difflib.SequenceMatcher(None, base_lines, tree_lines,
                                      autojunk=False)
    hunks = []
    # The tree as each block will find it: every block before this one is
    # back, so the occurrence counted below is the one the restore will pick,
    # not the baseline's.
    placed = list(tree_lines)
    inserted = 0
    for tag, i1, i2, j1, _ in matcher.get_opcodes():
        if tag != "delete":
            continue
        removed = [line for line in base_lines[i1:i2]
                   if include.match(line)]
        if not removed:
            continue
        after = base_lines[i1 - 1] if i1 else ""
        before = base_lines[i2] if i2 < len(base_lines) else ""
        anchor = j1 - 1 + inserted
        n = 1 + sum(1 for spot in occurrences(placed, after, before)
                    if spot < anchor)
        placed[anchor + 1:anchor + 1] = removed
        inserted += len(removed)
        hunks.append({
            "after": after,
            "before": before,
            "n": n,
            "add": removed,
        })
    return hunks, placed


def generate(baseline_dir, tree_dir, directory, include, ref="", exclude=()):
    """The manifest for `tree_dir` as a damaged copy of `baseline_dir`.

    Walks `directory` in both trees and records each file's blocks (see
    `file_hunks`). `exclude` names subtrees of `directory` another manifest
    owns; they are recorded, not repaired here.
    """
    base_root = os.path.join(baseline_dir, directory)
    tree_root = os.path.join(tree_dir, directory)
    files = {}
    for dirpath, dirnames, filenames in os.walk(base_root):
        dirnames.sort()
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, base_root)
            if excluded(rel, exclude):
                continue
            other = os.path.join(tree_root, rel)
            if not os.path.isfile(other):
                continue
            base_lines = read_lines(full)
            tree_lines = read_lines(other)
            if base_lines == tree_lines:
                continue
            hunks, _ = file_hunks(base_lines, tree_lines, include)
            if hunks:
                files[rel] = hunks
    return {
        "baseline": baseline_note(baseline_dir, ref, directory),
        "directory": directory,
        "include": include.pattern,
        "exclude": list(exclude),
        "files": files,
    }


def write_manifest(path, manifest):
    """One block per line, so a regenerated manifest diffs by block."""
    out = ["{",
           '  "baseline": %s,' % json.dumps(manifest["baseline"]),
           '  "directory": %s,' % json.dumps(manifest["directory"]),
           '  "include": %s,' % json.dumps(manifest["include"])]
    if manifest.get("exclude"):
        out.append('  "exclude": %s,' % json.dumps(manifest["exclude"]))
    out.append('  "files": {')
    names = sorted(manifest["files"])
    for number, name in enumerate(names):
        out.append("    %s: [" % json.dumps(name))
        hunks = manifest["files"][name]
        for index, hunk in enumerate(hunks):
            line = "      " + json.dumps(hunk, ensure_ascii=False)
            out.append(line + ("," if index + 1 < len(hunks) else ""))
        out.append("    ]" + ("," if number + 1 < len(names) else ""))
    out += ["  }", "}"]
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(out) + "\n")


def restore_manifest(tree, manifest, apply_restore, progress):
    """Report or restore one manifest's includes; the process exit status."""
    directory = manifest["directory"]
    include = include_matcher(manifest)
    files = manifest["files"]

    def say(text):
        print(PREFIX + directory + ": " + text)

    def fail(text):
        print("error: " + directory + ": " + text, file=sys.stderr)

    names = sorted(files)
    for name in names:
        if os.path.isabs(name) or ".." in name.split("/"):
            fail("the manifest names a path outside the tree: %s" % name)
            return 2

    absent = 0
    pending = []
    # One file at a time: a manifest's files are small, and handing them to a
    # process pool cost more in the pipe than the reading and matching did.
    for number, name in enumerate(names, 1):
        if number % SPIN_EVERY == 0:
            progress.spin("%s: checking %d/%d file(s)"
                          % (directory, number, len(files)))
        full = os.path.join(tree, directory, name)
        if not os.path.isfile(full):
            absent += 1
            continue
        lines = read_lines(full)
        inserted, unresolved = place(lines, files[name])
        if inserted or unresolved:
            pending.append((name, lines, inserted, unresolved))
    progress.done()

    restored = sum(len(inserted) for _, _, inserted, _ in pending)
    if not pending:
        say("every include in the manifest is already there (%d file(s) "
            "listed, %d not in this tree)" % (len(files), absent))
        return 0
    # The count is the report; the paths are a sample of it, because a file
    # that lost its includes never announces itself and the list is not what
    # a builder reads. Blocks with nowhere to go are failures, and stay named.
    for name, _, inserted, unresolved in pending[:SHOWN]:
        say("missing %d: %s" % (len(inserted), name))
        for line in unresolved:
            say("  cannot place " + line)
    if len(pending) > SHOWN:
        say("... and %d more file(s) with missing includes"
            % (len(pending) - SHOWN))
        unplaced = [line for _, _, _, lost_lines in pending[SHOWN:]
                    for line in lost_lines]
        for line in unplaced:
            say("  cannot place " + line)
    if not apply_restore:
        say("%d include line(s) missing from %d file(s); rerun with --apply "
            "to restore them" % (restored, len(pending)))
        return 1

    failed = 0
    unresolved = 0
    lost = 0
    for number, (name, lines, _, unplaced) in enumerate(pending, 1):
        progress.bar(number, len(pending), directory + ": restoring")
        path = os.path.join(tree, directory, name)
        try:
            with open(path, "w", encoding="utf-8", errors="replace",
                      newline="") as fh:
                fh.writelines(lines)
        except OSError as error:
            failed += 1
            progress.done()
            fail("could not write %s: %s" % (name, error))
            continue
        # Verify the write instead of trusting it: the restore, run over the
        # file as it now is, must have nothing left to do, and every include
        # the manifest names must be in the file.
        written = read_lines(path)
        again, still = place(list(written), files[name])
        if again or still:
            failed += 1
            fail("%s still needs repair after it was written: %s"
                 % (name, ", ".join(again + still)))
            continue
        missing = expected_includes(files[name], include) - includes_in(
            written, include)
        if missing:
            lost += 1
            fail("%s is missing %d include(s) after the repair"
                 % (name, len(missing)))
        unresolved += len(unplaced)
        for line in unplaced:
            fail("cannot place " + line + " in " + name)
    if failed or lost or unresolved:
        progress.done()
        fail("repair incomplete: %d file(s) not written, %d missing includes, "
             "%d block(s) without a home; the build would fail on these "
             "headers" % (failed, lost, unresolved))
        return 1
    progress.done()
    say("restored %d include line(s) in %d file(s)%s"
        % (restored, len(pending),
           "; %d manifest file(s) are not in this tree" % absent
           if absent else ""))
    return 0


def blob_sha(data):
    """The sha git would store `data` as, so a copy can be compared by hash."""
    digest = hashlib.sha1(b"blob %d\0" % len(data))
    digest.update(data)
    return digest.hexdigest()


def mirror_tree(chromium, ref):
    """{path: blob sha} for every file the mirror carries at `ref`."""
    proc = subprocess.run(["git", "-C", chromium, "ls-tree", "-r", "-z",
                           "--full-tree", ref], capture_output=True)
    if proc.returncode != 0:
        raise ValueError("cannot read %s at %s: %s"
                         % (chromium, ref,
                            proc.stderr.decode("utf-8", "replace").strip()))
    out = {}
    for record in proc.stdout.split(b"\0"):
        if not record:
            continue
        meta, _, path = record.partition(b"\t")
        fields = meta.split()
        if len(fields) != 3 or fields[1] != b"blob":
            continue
        out[path.decode("utf-8", "replace")] = fields[2].decode()
    return out


def source_files(tree):
    """(rel, full) for every source file the sweep compares, in tree order.

    The walk carries the tree-relative path down with it instead of asking the
    operating system for it once a file: `os.path.relpath` on a hundred
    thousand files cost more than reading them did. An entry's type arrives
    with the listing, so its own name is enough to know it is not a link.
    """
    tree = os.path.abspath(tree)
    stack = [(tree, "")]
    while stack:
        directory, rel_dir = stack.pop()
        try:
            with os.scandir(directory) as listing:
                entries = sorted(listing, key=lambda entry: entry.name)
        except OSError:
            continue
        subdirs = []
        for entry in entries:
            name = entry.name
            try:
                if entry.is_dir(follow_symlinks=False):
                    if name not in SWEEP_SKIP:
                        subdirs.append((entry.path, rel_dir + "/" + name
                                        if rel_dir else name))
                    continue
                if os.path.splitext(name)[1] not in SOURCE_EXTS:
                    continue
                if entry.is_symlink():
                    continue
            except OSError:
                continue
            yield (rel_dir + "/" + name if rel_dir else name), entry.path
        # Depth first, in name order, so a run visits what the last one did in
        # the order it did.
        stack.extend(reversed(subdirs))


def hash_chunk(chunk):
    """(files read, [(rel, sha)]) for the ones whose bytes differ.

    A file that cannot be read is left out, the same way the walk left one out
    before: the mirror carries it, the tree could not show what it holds, and
    a repair that guessed would write over a file it never read. The count of
    files read travels back with the differing ones so the caller can say how
    far the scan has got in a log.
    """
    differing = []
    for rel, full, sha in chunk:
        try:
            with open(full, "rb") as fh:
                data = fh.read()
        except OSError:
            continue
        if blob_sha(data) != sha:
            differing.append((rel, sha))
    return len(chunk), differing


def scan_candidates(tree, upstream, progress, pool):
    """(rel, sha) for every source file whose bytes differ from the mirror."""
    candidates = []
    checked = 0
    # A file the mirror does not carry is left alone, and reading it would be
    # work spent learning nothing.
    items = ((rel, full, upstream[rel])
             for rel, full in source_files(tree) if rel in upstream)
    for seen, differing in map_chunks(hash_chunk, chunks(items, CHUNK), pool):
        checked += seen
        candidates.extend(differing)
        progress.spin("sweep: %d source file(s) differ so far"
                      % len(candidates))
        progress.note("sweep: %d source file(s) checked, %d differ (%ds)"
                      % (checked, len(candidates),
                         int(time.monotonic() - progress.since)))
    return candidates


_COMPILED = {}


def compiled_include(pattern):
    """The include regex, compiled once per process rather than per chunk."""
    include = _COMPILED.get(pattern)
    if include is None:
        include = _COMPILED[pattern] = re.compile(pattern)
    return include


_READERS = {}


def blob_reader(chromium):
    """This worker's `git cat-file --batch`, started once and reused.

    Every file that differs needs its mirror copy, and a process per batch
    cost more than reading the blobs did. A worker keeps one for the whole
    pass, so the reads run beside the diffs in the other workers instead of
    ahead of them, one blob at a time, on the parent.
    """
    proc = _READERS.get(chromium)
    if proc is None or proc.poll() is not None:
        proc = subprocess.Popen(["git", "-C", chromium, "cat-file", "--batch"],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        _READERS[chromium] = proc
    return proc


def read_blob(proc, sha, chromium):
    """The bytes of `sha`, from a reader `blob_reader` handed out."""
    proc.stdin.write(sha.encode() + b"\n")
    proc.stdin.flush()
    header = proc.stdout.readline().split()
    if len(header) != 3:
        raise ValueError("cannot read blob %s from %s" % (sha, chromium))
    data = proc.stdout.read(int(header[2]))
    proc.stdout.read(1)
    return data


def compare_chunk(task):
    """What each file in this chunk needs, or None for one that needs nothing.

    `task` is a batch of (path, blob sha) from the tree, with the mirror to
    read each blob from: the diff and the insert are the repair itself, which
    is Python and holds the GIL, so this runs in a process and returns only
    the files the caller still has to write.
    """
    chromium, tree, pattern, entries = task
    include = compiled_include(pattern)
    reader = blob_reader(chromium)
    out = []
    for rel, sha in entries:
        blob = read_blob(reader, sha, chromium)
        base_lines = blob.decode("utf-8", "replace").splitlines(True)
        tree_lines = read_lines(os.path.join(tree, rel))
        hunks, _ = file_hunks(base_lines, tree_lines, include)
        if not hunks:
            out.append(None)
            continue
        lines = list(tree_lines)
        inserted, unresolved = place(lines, hunks)
        if inserted or unresolved:
            out.append((rel, lines, inserted, unresolved, hunks))
        else:
            out.append(None)
    return out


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

    It starts before the tree is hashed and is finished before the diff, so
    the download overlaps the scan instead of following it. `finish` is
    idempotent: the sweep calls it on the way in and again when it leaves, and
    only the first call waits for the fetch.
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
            # reason is the last fatal: line, and the sweep still runs.
            lines = [line.strip() for line in
                     error.decode("utf-8", "replace").splitlines()
                     if line.strip()]
            reasons = [line for line in lines
                       if "fatal:" in line or "error:" in line]
            detail = reasons[-1] if reasons else (lines[-1] if lines else "")
            print("warning: sweep: the mirror's source blobs could not be "
                  "fetched in one pack%s; reading them one at a time"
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
    is where the sweep's hour went. One filtered fetch asks for the pinned
    tree's smaller blobs at once, and the marker keeps a later run -- or the
    CI job that restores the cached mirror -- from asking a second time. A
    mirror that already holds every blob (a full clone) is left alone.
    """
    if not promisor_mirror(chromium):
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
        print("warning: sweep: cannot fetch the mirror's source blobs in one "
              "pack (%s); reading them one at a time" % error,
              file=sys.stderr)
        return BlobWarm()


def sweep(tree, chromium, ref, include, apply_restore, progress, jobs=1):
    """Repair every file in the tree, in any directory, from the mirror.

    The import deleted whole lines wherever it ran, so a file it stripped is
    one whose bytes differ from the mirror's copy at `ref` by those lines.
    Comparing every source file in the tree with its counterpart is what makes
    this the whole tree's repair rather than one directory's: no manifest has
    to be written, or regenerated, for a directory the build has not reached
    yet. Byte-identical files are skipped without a diff, and a file the
    mirror does not carry is left alone -- a dependency checkout's own copy,
    or a file Chromium never had.
    """
    upstream = mirror_tree(chromium, ref)

    def say(text):
        print(PREFIX + "sweep: " + text)

    # One pool for both passes: a process is forked once and answers the
    # reading and the comparing, rather than being started and reaped twice.
    pool = new_pool(jobs)
    # The mirror's blobs arrive in one fetch, beside the scan rather than after
    # it: the diff pass then reads them from disk.
    warm = start_blob_warm(chromium, ref)
    if warm.started:
        say("fetching the mirror's source blobs in one pack "
            "(blob:limit=%s)" % WARM_BLOB_LIMIT)
    try:
        candidates = scan_candidates(tree, upstream, progress, pool)
        progress.done()
        say("%d source file(s) differ from %s at %s"
            % (len(candidates), chromium, ref))
        warm.finish()
        compared = 0
        pending = []
        # The mirror's bytes are read inside the chunk that diffs them, so a
        # slow blob arrives beside another worker's diff rather than holding
        # up every diff behind it.
        tasks = ((chromium, tree, include.pattern, batch)
                 for batch in chunks(candidates, CHUNK))
        for results in map_chunks(compare_chunk, tasks, pool):
            for item in results:
                compared += 1
                if compared % SPIN_EVERY == 0:
                    progress.bar(compared, len(candidates), "sweep: comparing")
                    progress.note("sweep: compared %d of %d file(s) (%ds)"
                                  % (compared, len(candidates),
                                     int(time.monotonic() - progress.since)))
                if item is not None:
                    pending.append(item)
    finally:
        warm.finish()
        if pool is not None:
            pool.shutdown()

    progress.done()
    restored = sum(len(inserted) for _, _, inserted, _, _ in pending)
    if not pending:
        say("every include the import took is already back")
        return 0
    for rel, _, inserted, unresolved, _ in pending[:SHOWN]:
        say("missing %d: %s" % (len(inserted), rel))
        for line in unresolved:
            say("  cannot place " + line)
    if len(pending) > SHOWN:
        say("... and %d more file(s) with missing includes"
            % (len(pending) - SHOWN))
        for line in [line for rel, _, _, lost_lines, _ in pending[SHOWN:]
                     for line in lost_lines]:
            say("  cannot place " + line)
    if not apply_restore:
        say("%d include line(s) missing from %d file(s); rerun with --apply "
            "to restore them" % (restored, len(pending)))
        return 1

    failed = unresolved = 0
    for number, (rel, lines, _, unplaced, hunks) in enumerate(pending, 1):
        progress.bar(number, len(pending), "sweep: restoring")
        path = os.path.join(tree, rel)
        try:
            with open(path, "w", encoding="utf-8", errors="replace",
                      newline="") as fh:
                fh.writelines(lines)
        except OSError as error:
            failed += 1
            progress.done()
            print("error: sweep: could not write %s: %s" % (rel, error),
                  file=sys.stderr)
            continue
        # Verify the write: run the same blocks over the file as it now is
        # and it must have nothing left to do.
        again, still = place(list(read_lines(path)), hunks)
        if again or still:
            failed += 1
            print("error: sweep: %s still needs repair after it was written: "
                  "%s" % (rel, ", ".join(again + still)), file=sys.stderr)
        unresolved += len(unplaced)
        for line in unplaced:
            print("error: sweep: cannot place " + line + " in " + rel,
                  file=sys.stderr)
    if failed or unresolved:
        progress.done()
        print("error: sweep: repair incomplete: %d file(s) not written, "
              "%d block(s) without a home" % (failed, unresolved),
              file=sys.stderr)
        return 1
    progress.done()
    say("restored %d include line(s) in %d file(s)"
        % (restored, len(pending)))
    return 0


def main():
    ap = argparse.ArgumentParser(
        description="Put back the includes the Lumen source import removed: "
                    "from the manifests beside this script, or from a "
                    "chromium mirror with --sweep")
    ap.add_argument("--tree", default=".",
                    help="Chromium/Lumen source root (default: .)")
    ap.add_argument("--manifest", action="append", metavar="FILE",
                    help="a manifest to restore (repeatable; default: every "
                         "*%s beside this script)" % MANIFEST_SUFFIX)
    ap.add_argument("--apply", action="store_true",
                    help="write the includes instead of only listing them")
    ap.add_argument("--generate", action="store_true",
                    help="rebuild one manifest from --baseline and --tree")
    ap.add_argument("--baseline", metavar="DIR",
                    help="the undamaged tree --generate compares against")
    ap.add_argument("--baseline-ref", metavar="TEXT", default="",
                    help="what --baseline was, recorded in the manifest "
                         "(default: its git revision, or unversioned)")
    ap.add_argument("--dir", metavar="PATH",
                    help="tree-relative directory --generate records")
    ap.add_argument("--include-pattern", metavar="REGEX",
                    help="the include lines --generate records and the "
                         "repair owns")
    ap.add_argument("--exclude-dir", action="append", default=[],
                    metavar="PATH",
                    help="tree-relative subtree --generate leaves to another "
                         "manifest (repeatable)")
    ap.add_argument("--sweep", action="store_true",
                    help="repair every file in the tree, in any directory, by "
                         "comparing each one with --chromium at --ref (no "
                         "manifest needed; replaces the manifests)")
    ap.add_argument("--chromium", metavar="DIR",
                    help="chromium mirror checkout (git), for --sweep")
    ap.add_argument("--ref", metavar="REF",
                    help="chromium ref the mirror carries (pins/chromium.sha), "
                         "for --sweep")
    ap.add_argument("--jobs", type=int, default=DEFAULT_JOBS,
                    help="how many processes --sweep reads the tree with "
                         "(default: %d)" % DEFAULT_JOBS)
    args = ap.parse_args()
    if args.jobs < 1:
        print("error: --jobs must be at least 1", file=sys.stderr)
        return 2

    tree = os.path.abspath(args.tree)
    if not os.path.isdir(tree):
        print("error: no such tree: %s" % tree, file=sys.stderr)
        return 2

    if args.generate:
        if not args.baseline:
            print("error: --generate needs --baseline DIR", file=sys.stderr)
            return 2
        if not args.dir:
            print("error: --generate needs --dir PATH", file=sys.stderr)
            return 2
        if not args.include_pattern:
            print("error: --generate needs --include-pattern REGEX",
                  file=sys.stderr)
            return 2
        if not args.manifest or len(args.manifest) != 1:
            print("error: --generate writes exactly one --manifest FILE",
                  file=sys.stderr)
            return 2
        try:
            include = re.compile(args.include_pattern)
        except re.error as error:
            print("error: --include-pattern is not usable: %s" % error,
                  file=sys.stderr)
            return 2
        baseline = os.path.abspath(args.baseline)
        if not os.path.isdir(os.path.join(baseline, args.dir)):
            print("error: no %s under %s" % (args.dir, baseline),
                  file=sys.stderr)
            return 2
        exclude = []
        for path in args.exclude_dir:
            clean = os.path.normpath(path).strip("/")
            if os.path.isabs(path) or ".." in clean.split("/"):
                print("error: --exclude-dir must stay inside the tree: %s"
                      % path, file=sys.stderr)
                return 2
            if clean == args.dir:
                print("error: --exclude-dir cannot be the whole directory: %s"
                      % path, file=sys.stderr)
                return 2
            if not clean.startswith(os.path.normpath(args.dir).strip("/")
                                    + "/"):
                print("error: --exclude-dir is outside %s: %s"
                      % (args.dir, path), file=sys.stderr)
                return 2
            exclude.append(os.path.relpath(clean, args.dir))
        manifest = generate(baseline, tree, args.dir, include,
                            args.baseline_ref, exclude)
        write_manifest(args.manifest[0], manifest)
        blocks = sum(len(hunks) for hunks in manifest["files"].values())
        message = (PREFIX + "%s: wrote %d block(s) in %d file(s) to %s"
                   % (args.dir, blocks, len(manifest["files"]),
                      args.manifest[0]))
        if manifest["exclude"]:
            message += " (leaving %s to another manifest)" % ", ".join(
                manifest["exclude"])
        print(message)
        return 0

    if args.sweep:
        for needed in ("chromium", "ref"):
            if not getattr(args, needed):
                print("error: --sweep needs --%s" % needed, file=sys.stderr)
                return 2
        try:
            include = re.compile(args.include_pattern or QUOTED_INCLUDE)
        except re.error as error:
            print("error: --include-pattern is not usable: %s" % error,
                  file=sys.stderr)
            return 2
        return sweep(tree, args.chromium, args.ref, include, args.apply,
                     Progress(), args.jobs)

    paths = args.manifest or default_manifests()
    if not paths:
        print("error: no *%s found; nothing to restore" % MANIFEST_SUFFIX,
              file=sys.stderr)
        return 2
    progress = Progress()
    status = 0
    for path in paths:
        try:
            manifest = load_manifest(path)
        except (OSError, ValueError) as error:
            print("error: cannot read %s: %s" % (path, error),
                  file=sys.stderr)
            return 2
        status = max(status, restore_manifest(tree, manifest, args.apply,
                                             progress))
    return status


if __name__ == "__main__":
    sys.exit(main())
