#!/usr/bin/env python3
"""Put back the headers an include names that the tree does not hold.

The Lumen import did not only delete include lines. It also dropped files the
surviving code still includes: `mojo/public/cpp/bindings/connector.h` includes
`mojo/public/cpp/system/handle_signal_tracker.h`, `ci/mojo-includes.json` puts
that include back, and the header itself is not in the checkout at all, so the
first translation unit to reach the connector stops on

  fatal error: 'mojo/public/cpp/system/handle_signal_tracker.h' file not found

A header that is empty is a source-check finding and a header that lost its
includes is an include finding; a header that is not there is neither, and no
stage looked for one. This tool does: every quoted `#include` in the tree is
resolved the way the compiler resolves it, first beside the file that names it
and then from the source root, and a target that is in neither place is
restored from the chromium mirror at the pinned revision, the same upstream
content `restore-imported-includes.py` restores lines from and
`restore-truncated-sources.py --restore-dir` restores whole subtrees from.
Only a target Lumen's base still tracks is restored. The pin is older than
Lumen's base, so the mirror can carry a header the base has since removed
(mojo's handle_signal_tracker.h), and restoring that would put back a file
that is not the base's; it is named and left alone instead.

Only quoted includes are followed. An angle-bracket include is resolved through
the `-I` roots of whatever build evaluates it, which this tool does not carry,
so a target it cannot find there is not evidence that the tree lacks it, and
`#include <string>` is not a missing file. A quoted include whose target is
under `gen/` is generated into the build directory rather than checked in, and
one the mirror does not carry either is a dependency checkout, a per-platform
file or a file Lumen legitimately never had; both are reported, never guessed
at. A restored file is scanned in turn, because the header that was missing can
include another one that is. Each write is only made when the mirror's blob
reads in full, so a failed fetch leaves the tree as it was, and a second run
writes nothing.

Usage:
  restore-missing-includes.py --tree DIR --chromium DIR --ref REF --apply
  restore-missing-includes.py --tree DIR --chromium DIR --ref REF

Without --apply nothing is written and an exit status of 1 means the tree has
an include whose target the mirror can restore.
"""
import argparse
import collections
import os
import re
import subprocess
import sys

SOURCE_EXTENSIONS = frozenset((
    ".h", ".hh", ".hpp", ".hxx", ".inc", ".ipp",
    ".cc", ".cpp", ".cxx", ".c", ".mm", ".m",
))
SKIP_DIRS = frozenset((".git", "out", "gen", "node_modules", ".cipd"))
INCLUDE_RE = re.compile(r'^[ \t]*#[ \t]*include[ \t]*"([^"\n]+)"', re.M)
SHOWN = 10
# A checked-in table or blob is not a file whose includes matter, and reading
# it is the slowest part of a walk over a Chromium-sized tree.
MAX_BYTES = 4 * 1024 * 1024


def iter_sources(tree):
    for dirpath, dirnames, filenames in os.walk(tree):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for fn in sorted(filenames):
            if os.path.splitext(fn)[1] not in SOURCE_EXTENSIONS:
                continue
            path = os.path.join(dirpath, fn)
            if os.path.islink(path):
                continue
            yield os.path.relpath(path, tree).replace(os.sep, "/")


def text_of(path):
    try:
        if os.path.getsize(path) > MAX_BYTES:
            return ""
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return ""
    if b"\0" in data[:4096]:
        return ""
    return data.decode("utf-8", "replace")


def candidates(relfile, include):
    """Where the compiler looks for a quoted include, root-relative.

    The including file's own directory comes first, then the source root the
    build's `-I` flags always carry. Anything that escapes the tree, names a
    build flag or is absolute is not a path this tool can place.
    """
    include = include.replace("\\", "/")
    if not include or include.startswith("/") or "$" in include or "%" in include:
        return []
    places = []
    for rel in (os.path.join(os.path.dirname(relfile), include), include):
        rel = os.path.normpath(rel).replace(os.sep, "/")
        if rel in (".", "") or rel == ".." or rel.startswith("../") or \
                rel.startswith("/"):
            continue
        if rel not in places:
            places.append(rel)
    return places


def generated(rel):
    return rel.startswith("gen/") or rel.startswith("out/")


def base_file_set(tree):
    """Paths Lumen's base tracks, nested DEPS checkouts included.

    The mirror is pinned to a Chromium revision, and Lumen's base moves: an
    include the pin still carries can name a header Lumen has since removed
    (connector.h's handle_signal_tracker.h). Restoring it would put back a file
    the base does not have, so the base's own file list decides. A tree with
    no git checkout has no base to consult, and then nothing is restored.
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


def base_homes(base, tails, relfile, include):
    """Where in Lumen's base this include's target lives, if it lives at all.

    The source root and the including file's own directory are the two places
    the compiler looks without an include root. A path with a directory in it
    also resolves under whichever `-I` root the build passes, so a base file
    that ends with the include is the evidence that the header is still the
    base's, wherever its root is.
    """
    homes = [rel for rel in candidates(relfile, include) if rel in base]
    include = include.replace("\\", "/")
    if "/" in include:
        suffix = "/" + os.path.normpath(include).replace(os.sep, "/")
        parts = suffix.rsplit("/", 2)
        tail = "/".join(parts[-2:])
        matches = [rel for rel in tails.get(tail, ()) if rel.endswith(suffix)]
        homes.extend(sorted(matches, key=len))
    out = []
    for rel in homes:
        if rel not in out:
            out.append(rel)
    return out


def resolve(tree, relfile, include):
    """('present' | 'generated' | 'missing', [candidate rel, ...])."""
    places = candidates(relfile, include)
    if not places:
        return "skip", places
    if any(os.path.isfile(os.path.join(tree, rel)) for rel in places):
        return "present", places
    if any(generated(rel) for rel in places):
        return "generated", places
    return "missing", places


def missing_includes(tree):
    for relfile in iter_sources(tree):
        for include in INCLUDE_RE.findall(text_of(os.path.join(tree, relfile))):
            kind, places = resolve(tree, relfile, include)
            if kind == "missing":
                yield relfile, include, places


def mirror_blob(mirror, ref, rel):
    """The mirror's bytes for rel at ref, or None when it does not carry it."""
    spec = "%s:%s" % (ref, rel)
    probe = subprocess.run(["git", "-C", mirror, "cat-file", "-e", spec],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if probe.returncode != 0:
        return None
    show = subprocess.run(["git", "-C", mirror, "cat-file", "-p", spec],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if show.returncode != 0:
        return None
    return show.stdout


def write_restored(tree, rel, data):
    path = os.path.join(tree, rel)
    os.makedirs(os.path.dirname(path) or tree, exist_ok=True)
    with open(path, "wb") as fh:
        fh.write(data)


def main():
    ap = argparse.ArgumentParser(
        description="Restore headers a quoted include names but the tree "
                    "does not hold.")
    ap.add_argument("--tree", default=".", metavar="DIR",
                    help="the synced, patched source root (default: .)")
    ap.add_argument("--chromium", required=True, metavar="DIR",
                    help="chromium mirror checkout that carries the pin")
    ap.add_argument("--ref", required=True, metavar="REF",
                    help="the revision the mirror carries")
    ap.add_argument("--apply", action="store_true",
                    help="write the restored files (default: report only)")
    ap.add_argument("--show", type=int, default=SHOWN, metavar="N",
                    help="paths to name before counting the rest (default: %d)"
                         % SHOWN)
    args = ap.parse_args()

    tree = os.path.abspath(args.tree)
    if not os.path.isdir(tree):
        print("restore-missing-includes: no tree at %s" % tree, file=sys.stderr)
        return 2
    probe = subprocess.run(["git", "-C", args.chromium, "rev-parse", "--git-dir"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if probe.returncode != 0:
        print("restore-missing-includes: %s is not a git checkout"
              % args.chromium, file=sys.stderr)
        return 2
    probe = subprocess.run(["git", "-C", args.chromium, "cat-file", "-e",
                            "%s^{commit}" % args.ref],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if probe.returncode != 0:
        print("restore-missing-includes: the mirror does not carry %s"
              % args.ref, file=sys.stderr)
        return 2

    base = base_file_set(tree)
    tails = base_tails(base) if base is not None else {}
    queue = collections.deque(missing_includes(tree))
    pending_keys = set((relfile, include) for relfile, include, _p in queue)
    seen = set()
    restored = []
    restorable = set()
    unrestorable = []
    stale = []

    while queue:
        relfile, include, places = queue.popleft()
        key = (relfile, include)
        if key in seen:
            continue
        seen.add(key)
        if any(rel in restorable for rel in places):
            continue
        if base is not None:
            homes = base_homes(base, tails, relfile, include)
            if not homes:
                stale.append((include, relfile))
                continue
            places = homes
        for rel in places:
            data = mirror_blob(args.chromium, args.ref, rel)
            if data is None:
                continue
            restorable.add(rel)
            if args.apply:
                write_restored(tree, rel, data)
                restored.append(rel)
            # What the restored file includes is the next thing to look for,
            # in report mode too: the mirror's bytes already say so.
            for nested in INCLUDE_RE.findall(data.decode("utf-8", "replace")):
                kind, nested_places = resolve(tree, rel, nested)
                if kind == "missing" and (rel, nested) not in pending_keys:
                    pending_keys.add((rel, nested))
                    queue.append((rel, nested, nested_places))
            break
        else:
            unrestorable.append((include, relfile))

    for rel in sorted(restored)[:args.show]:
        print("==> restore-missing-includes: restored %s" % rel)
    if len(restored) > args.show:
        print("==> restore-missing-includes: ... and %d more"
              % (len(restored) - args.show))
    for include, relfile in sorted(set(stale))[:args.show]:
        print("restore-missing-includes: %s is named by %s but is not in "
              "Lumen's base; leaving it" % (include, relfile), file=sys.stderr)
    if len(set(stale)) > args.show:
        print("restore-missing-includes: ... and %d more that Lumen's base does "
              "not have" % (len(set(stale)) - args.show), file=sys.stderr)
    for include, relfile in sorted(set(unrestorable))[:args.show]:
        print("restore-missing-includes: %s is named by %s but neither the "
              "tree nor the mirror carries it" % (include, relfile),
              file=sys.stderr)
    if len(set(unrestorable)) > args.show:
        print("restore-missing-includes: ... and %d more that neither the tree "
              "nor the mirror carries" % (len(set(unrestorable)) - args.show),
              file=sys.stderr)

    if args.apply:
        print("==> restore-missing-includes: %d restored, %d left to their "
              "build or platform, %d no longer in Lumen's base"
              % (len(restored), len(set(unrestorable)), len(set(stale))))
        return 0

    for rel in sorted(restorable)[:args.show]:
        print("==> restore-missing-includes: would restore %s" % rel)
    if len(restorable) > args.show:
        print("==> restore-missing-includes: ... and %d more"
              % (len(restorable) - args.show))
    print("==> restore-missing-includes: %d to restore, %d left to their build "
          "or platform, %d no longer in Lumen's base"
          % (len(restorable), len(set(unrestorable)), len(set(stale))))
    return 1 if restorable else 0


if __name__ == "__main__":
    sys.exit(main())
