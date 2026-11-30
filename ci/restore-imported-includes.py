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

The mirror is pinned to a Chromium revision, and Lumen's base moves: a block
the pin still carries can name a header Lumen has since removed, and putting
that line back leaves the tree referencing a file nothing has (connector.h's
`handle_signal_tracker.h` did exactly that). So both paths ask the tree's own
base, read once from its git checkouts, which lines are still its damage. A
quoted include whose target is in neither the checkout nor the base, at the
source root, beside the file or under an include root the base's paths reveal,
is skipped and named; the rest of the block goes back where it was. A tree
with no git base has nothing to ask, and keeps the old behaviour.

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
# task is a batch of files rather than one.
DEFAULT_JOBS = min(4, os.cpu_count() or 1)
CHUNK = 256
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


QUOTED_INCLUDE = re.compile(r'^\s*#\s*include\s+"([^"]+)"')


def base_file_set(tree):
    """Paths Lumen's base tracks, nested DEPS checkouts included.

    The mirror is pinned to a Chromium revision, and Lumen's base moves: a
    block the pin still has can name a header Lumen has since removed
    (connector.h's handle_signal_tracker.h). Restoring that line would leave
    the tree referencing a file nothing has, so the base's own file list
    decides which lines of a block are still the import's damage. A tree with
    no git checkout has no base to consult, and then nothing is filtered.
    """
    files = set()
    found = False
    for dirpath, dirnames, _filenames in os.walk(tree):
        dirnames[:] = sorted(d for d in dirnames if d != ".git")
        if not os.path.exists(os.path.join(dirpath, ".git")):
            continue
        found = True
        proc = subprocess.run(["git", "-C", dirpath, "-c", "gc.auto=0",
                               "ls-tree", "-r", "--name-only", "HEAD"],
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if proc.returncode != 0:
            continue
        prefix = os.path.relpath(dirpath, tree).replace(os.sep, "/")
        prefix = "" if prefix == "." else prefix + "/"
        for line in proc.stdout.decode("utf-8", "replace").splitlines():
            if line:
                files.add(prefix + line)
    return files if found else None


def base_tails(base):
    """{last two path components: [base paths]} so a suffix lookup is small."""
    index = {}
    for rel in base:
        parts = rel.rsplit("/", 2)
        tail = "/".join(parts[-2:]) if len(parts) >= 2 else parts[0]
        index.setdefault(tail, []).append(rel)
    return index


def include_places(rel, include):
    include = include.replace("\\", "/")
    if not include or include.startswith("/") or "$" in include or "%" in include:
        return []
    places = []
    for relpath in (os.path.join(os.path.dirname(rel), include), include):
        relpath = os.path.normpath(relpath).replace(os.sep, "/")
        if relpath in (".", "") or relpath == ".." or \
                relpath.startswith("../") or relpath.startswith("/"):
            continue
        if relpath not in places:
            places.append(relpath)
    return places


def include_has_home(tree, base, tails, rel, line):
    """True when a restored include line names something Lumen's base keeps.

    A target already in the checkout is kept whatever its history: a patch
    that adds a header adds the includes that name it too. Otherwise the base
    decides: the source root and the including file's directory first, then,
    for a path with a directory in it, any base file that ends with it, which
    is how a header under an include root this tool does not carry is found.
    """
    m = QUOTED_INCLUDE.match(line)
    if not m:
        return True
    include = m.group(1)
    if include.startswith("gen/") or include.startswith("out/"):
        return True
    places = include_places(rel, include)
    if any(os.path.isfile(os.path.join(tree, p)) for p in places):
        return True
    if base is None:
        return True
    if any(p in base for p in places):
        return True
    if "/" in include:
        suffix = "/" + os.path.normpath(include).replace(os.sep, "/")
        parts = suffix.rsplit("/", 2)
        tail = "/".join(parts[-2:])
        for candidate in tails.get(tail, ()):
            if candidate.endswith(suffix):
                return True
    return False


def keep_hunks(tree, base, tails, rel, hunks):
    """The hunks without the include lines Lumen's base no longer has.

    A block that loses every line is dropped; the anchors of the others are
    unchanged, so what is kept goes back where it was.
    """
    kept = []
    dropped = []
    for hunk in hunks:
        add = []
        for line in hunk.get("add", []):
            if include_has_home(tree, base, tails, rel, line):
                add.append(line)
            else:
                dropped.append(line)
        if add:
            new = dict(hunk)
            new["add"] = add
            kept.append(new)
    return kept, dropped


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


def restore_manifest(tree, manifest, apply_restore, progress,
                     base=None, tails=None):
    """Report or restore one manifest's includes; the process exit status."""
    directory = manifest["directory"]
    include = include_matcher(manifest)
    files = manifest["files"]
    skipped = []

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
        hunks = files[name]
        if base is not None:
            rel = (directory + "/" + name) if directory else name
            hunks, dropped = keep_hunks(tree, base, tails, rel, hunks)
            skipped.extend(dropped)
        if not hunks:
            continue
        lines = read_lines(full)
        inserted, unresolved = place(lines, hunks)
        if inserted or unresolved:
            pending.append((name, lines, inserted, unresolved, hunks))
    progress.done()

    if skipped:
        say("skipping %d include line(s) Lumen's base no longer has"
            % len(skipped))
        for line in skipped[:SHOWN]:
            say("  skipping " + line.rstrip("\n"))
    restored = sum(len(inserted) for _, _, inserted, _, _ in pending)
    if not pending:
        say("every include in the manifest is already there (%d file(s) "
            "listed, %d not in this tree)" % (len(files), absent))
        return 0
    # The count is the report; the paths are a sample of it, because a file
    # that lost its includes never announces itself and the list is not what
    # a builder reads. Blocks with nowhere to go are failures, and stay named.
    for name, _, inserted, unresolved, _ in pending[:SHOWN]:
        say("missing %d: %s" % (len(inserted), name))
        for line in unresolved:
            say("  cannot place " + line)
    if len(pending) > SHOWN:
        say("... and %d more file(s) with missing includes"
            % (len(pending) - SHOWN))
        unplaced = [line for _, _, _, lost_lines, _ in pending[SHOWN:]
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
    for number, (name, lines, _, unplaced, hunks) in enumerate(pending, 1):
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
        again, still = place(list(written), hunks)
        if again or still:
            failed += 1
            fail("%s still needs repair after it was written: %s"
                 % (name, ", ".join(again + still)))
            continue
        missing = expected_includes(hunks, include) - includes_in(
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
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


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
    """[(rel, sha)] for the files in this chunk whose bytes differ.

    A file that cannot be read is left out, the same way the walk left one out
    before: the mirror carries it, the tree could not show what it holds, and
    a repair that guessed would write over a file it never read.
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
    return differing


def scan_candidates(tree, upstream, progress, pool):
    """(rel, sha) for every source file whose bytes differ from the mirror."""
    candidates = []
    # A file the mirror does not carry is left alone, and reading it would be
    # work spent learning nothing.
    items = ((rel, full, upstream[rel])
             for rel, full in source_files(tree) if rel in upstream)
    for differing in map_chunks(hash_chunk, chunks(items, CHUNK), pool):
        progress.spin("sweep: %d source file(s) differ so far"
                      % len(candidates))
        candidates.extend(differing)
    return candidates


def compare_chunk(task):
    """What each file in this chunk lost, or None for one that lost nothing.

    `task` is the mirror's bytes for a batch of files beside the tree they
    came from: the diff is Python and holds the GIL, so it runs in a process.
    The blocks come back with the tree's own lines rather than placed, because
    which lines Lumen's base still has is a question for the parent, where the
    base is read once instead of once per worker.
    """
    tree, pattern, entries = task
    include = re.compile(pattern)
    out = []
    for rel, blob in entries:
        base_lines = blob.decode("utf-8", "replace").splitlines(True)
        tree_lines = read_lines(os.path.join(tree, rel))
        hunks, _ = file_hunks(base_lines, tree_lines, include)
        out.append((rel, tree_lines, hunks) if hunks else None)
    return out


def read_blobs(chromium, shas):
    """Yield (sha, bytes) from one cat-file process, in the order asked."""
    proc = subprocess.Popen(["git", "-C", chromium, "cat-file", "--batch"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        for sha in shas:
            proc.stdin.write(sha.encode() + b"\n")
            proc.stdin.flush()
            header = proc.stdout.readline().split()
            if len(header) != 3:
                raise ValueError("cannot read blob %s from %s"
                                 % (sha, chromium))
            yield sha, proc.stdout.read(int(header[2]))
            proc.stdout.read(1)
    finally:
        proc.stdin.close()
        proc.wait()


def sweep(tree, chromium, ref, include, apply_restore, progress, jobs=1,
          base=None, tails=None):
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
    try:
        candidates = scan_candidates(tree, upstream, progress, pool)
        progress.done()
        say("%d source file(s) differ from %s at %s"
            % (len(candidates), chromium, ref))
        blobs = read_blobs(chromium, [sha for _rel, sha in candidates])
        pairs = [(rel, blob) for (rel, _sha), (_from_mirror, blob)
                 in zip(candidates, blobs)]
        compared = 0
        pending = []
        skipped = []
        tasks = ((tree, include.pattern, batch)
                 for batch in chunks(pairs, CHUNK))
        for results in map_chunks(compare_chunk, tasks, pool):
            for item in results:
                compared += 1
                if compared % SPIN_EVERY == 0:
                    progress.bar(compared, len(pairs), "sweep: comparing")
                if item is None:
                    continue
                rel, tree_lines, hunks = item
                if base is not None:
                    hunks, dropped = keep_hunks(tree, base, tails, rel, hunks)
                    skipped.extend(dropped)
                if not hunks:
                    continue
                lines = list(tree_lines)
                inserted, unresolved = place(lines, hunks)
                if inserted or unresolved:
                    pending.append((rel, lines, inserted, unresolved, hunks))
    finally:
        if pool is not None:
            pool.shutdown()

    progress.done()
    if skipped:
        say("skipping %d include line(s) Lumen's base no longer has"
            % len(skipped))
        for line in skipped[:SHOWN]:
            say("  skipping " + line.rstrip("\n"))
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

    # Lumen's base decides which lines of a block are still the import's
    # damage, so it is read once for the run rather than once per manifest.
    base = base_file_set(tree)
    tails = base_tails(base) if base is not None else {}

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
                     Progress(), args.jobs, base=base, tails=tails)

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
                                             progress, base=base,
                                             tails=tails))
    return status


if __name__ == "__main__":
    sys.exit(main())
