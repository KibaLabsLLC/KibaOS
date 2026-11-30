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

A mirror is what a build with network has. A build without one still needs the
header its include names, so the targets no mirror carries are checked in
beside this tool and read from `--pinned` when the mirror is absent, its fetch
failed or the blob will not read; without that, the include line comes back and
ninja stops on it hours later, in a translation unit that did not lose it.

Only quoted includes are followed. An angle-bracket include is resolved through
the `-I` roots of whatever build evaluates it, which this tool does not carry,
so a target it cannot find there is not evidence that the tree lacks it, and
`#include <string>` is not a missing file. A quoted include whose target is
under `gen/` is generated into the build directory rather than checked in, and
one neither the mirror nor the pinned copies carry is a dependency checkout, a
per-platform file or a file Lumen legitimately never had; both are reported,
never guessed at. A restored file is scanned in turn, because the header that
was missing can include another one that is. Each write is only made when a
source reads in full, so a failed fetch leaves the tree as it was, and a second
run writes nothing.

Usage:
  restore-missing-includes.py --tree DIR --chromium DIR --ref REF --apply
  restore-missing-includes.py --tree DIR --chromium DIR --ref REF
  restore-missing-includes.py --tree DIR --pinned DIR --apply

Without --apply nothing is written and an exit status of 1 means the tree has
an include whose target the mirror or the pinned copies can restore.
"""
import argparse
import collections
import os
import re
import subprocess
import sys

from mirror_warm import WARM_BLOB_LIMIT, start_blob_warm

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


def pinned_blob(root, rel):
    """The pinned copy at root for rel, or None when it does not carry it."""
    path = os.path.join(root, rel)
    try:
        if not os.path.isfile(path) or os.path.getsize(path) > MAX_BYTES:
            return None
        with open(path, "rb") as fh:
            return fh.read()
    except OSError:
        return None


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
    ap.add_argument("--chromium", metavar="DIR",
                    help="chromium mirror checkout that carries the pin")
    ap.add_argument("--ref", metavar="REF",
                    help="the revision the mirror carries")
    ap.add_argument("--pinned", metavar="DIR",
                    default=os.path.join(
                        os.path.dirname(os.path.abspath(__file__)),
                        "missing-includes"),
                    help="copies checked in beside this tool, restored when "
                         "the mirror is absent or does not carry the target "
                         "(default: missing-includes beside this tool)")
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
    if bool(args.chromium) != bool(args.ref):
        print("restore-missing-includes: --chromium needs --ref and --ref "
              "needs --chromium", file=sys.stderr)
        return 2
    if args.chromium:
        probe = subprocess.run(
            ["git", "-C", args.chromium, "rev-parse", "--git-dir"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if probe.returncode != 0:
            print("restore-missing-includes: %s is not a git checkout"
                  % args.chromium, file=sys.stderr)
            return 2
        probe = subprocess.run(["git", "-C", args.chromium, "cat-file", "-e",
                                "%s^{commit}" % args.ref],
                               stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)
        if probe.returncode != 0:
            print("restore-missing-includes: the mirror does not carry %s"
                  % args.ref, file=sys.stderr)
            return 2

    # The mirror is blobless, so every header it has never fetched is a server
    # round trip of its own, and a damaged tree names thousands of them; the
    # one-pack fetch covers them all while the tree is walked, and the marker
    # it leaves means the sweep before this stage already made it free.
    warm = start_blob_warm(args.chromium, args.ref)
    if warm.started:
        print("==> restore-missing-includes: fetching the mirror's source "
              "blobs in one pack (blob:limit=%s)" % WARM_BLOB_LIMIT,
              flush=True)
    try:
        queue = collections.deque(missing_includes(tree))
    finally:
        warm.finish()
    pending_keys = set((relfile, include) for relfile, include, _p in queue)
    seen = set()
    restored = []
    restorable = set()
    unrestorable = []

    while queue:
        relfile, include, places = queue.popleft()
        key = (relfile, include)
        if key in seen:
            continue
        seen.add(key)
        if any(rel in restorable for rel in places):
            continue
        for rel in places:
            data = (mirror_blob(args.chromium, args.ref, rel)
                    if args.chromium else None)
            if data is None:
                data = pinned_blob(args.pinned, rel)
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
              "build or platform" % (len(restored), len(unrestorable)))
        return 0

    for rel in sorted(restorable)[:args.show]:
        print("==> restore-missing-includes: would restore %s" % rel)
    if len(restorable) > args.show:
        print("==> restore-missing-includes: ... and %d more"
              % (len(restorable) - args.show))
    print("==> restore-missing-includes: %d to restore, %d left to their build "
          "or platform" % (len(restorable), len(unrestorable)))
    return 1 if restorable else 0


if __name__ == "__main__":
    sys.exit(main())
