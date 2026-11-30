#!/usr/bin/env python3
"""Repair GN files that the Lumen pruner broke by deleting value lines.

The Lumen source drop removes whole lines whose quoted strings reference
pruned paths (//chrome/*, vendored rust crate sources, toolchain stamps, ...).
Any such file that GN loads then fails to parse. This tool:

  1. parses every .gn/.gni file in the Lumen tree with a GN-compatible
     tokenizer/parser and collects syntax-broken files. A dependency can ship
     its generator's BUILD.gn template (SwiftShader's llvm-16.0 checkout has
     scripts/template_BUILD.gn, with %$% substitutions where sources and deps
     are spliced in) -- gn never loads one, so templates are not GN and are
     not scanned,
  2. also collects gnrt-generated rust crate files whose `sources`/`inputs`
     lists the pruner emptied to `[]`, and those it left naming fewer `.rs`
     files than the vendored crate holds. Both still parse, so they are never
     a step 1 finding, but rustc discovers files GN never declared and
     rustc_wrapper.py fails the build on them ("Rust source file or input not
     in GN sources"), which is a compile-time failure no GN parse catches,
  3. repairs each file by re-adding the deleted lines:
       * gnrt-generated rust crate files: restore cargo_crate assignments
         aligned against the upstream chromium mirror at the pinned sha,
         falling back to values regenerated from the local vendored crates
         (crate_root, sources) or Cargo.toml (package metadata),
       * emptied or short rust crate `sources`/`inputs` lists: sources are
         refilled from the vendored crate's own src/ tree, inputs from the
         upstream mirror's list (gnrt takes them from `extra_input_roots`)
         or, when no mirror is at hand, from the non-.rs files under the
         vendored crate's src/ tree and the files its sources read with
         `include!`, `include_str!` or `include_bytes!` from the roots beside
         it (read-fonts' generated/ tree is one, flate2's README.md another),
         which is what `extra_input_roots` names;
         each upstream entry is kept only when the path it names exists in
         the checkout, and a list that already names some files gets only the
         missing ones, at the sorted position gnrt would have written them,
       * other files: difflib alignment against upstream; upstream-inserted
         lines are adopted only when every //... path they reference exists
         locally, so drifted content is never reverted,
  4. re-parses every repaired file and only emits syntax-valid repairs.

Discovery and repair run on separate threads: one thread classifies files as
it walks the tree and --jobs workers repair them while the walk continues.
Each repair reads and writes only its own file, so the result is the same for
any worker count and only the time it takes changes.

Repaired files are written to --out preserving relative paths; the caller
overlays them on the Lumen checkout and records the diff as a KibaOS patch.
With --apply they are written back into the checkout itself, which is what the
chromiumos-ash package build runs before ninja so a crate the series does not
name is refilled on every build; --apply needs no --out, and --chromium/--ref
stay optional because the vendored tree supplies both lists (a mirror only
makes `inputs` match upstream's exactly).

Nothing here lists every file it touches. A pruner that stripped a thousand
GN files leaves a report nobody reads to the end, while the one line that
matters scrolls away. A run therefore draws a spinner while it walks, an
ASCII bar while it classifies and repairs, names a sample of the paths it
changed or could not change, and counts the rest. A redirected stream gets the
counts and the sample with no animation, so a build log stays readable.

Requires python3 (>= 3.8) and git.
"""
import argparse
import collections
import difflib
import os
import queue
import re
import subprocess
import sys
import threading
import time

from mirror_warm import WARM_BLOB_LIMIT, start_blob_warm

RUST_FILE_RE = re.compile(r"^third_party/rust/[^/]+/v[^/]+/BUILD\.gn$")
# A dependency can ship the generator's own BUILD.gn template: SwiftShader's
# llvm-16.0 checkout has scripts/template_BUILD.gn, with %$% substitutions where
# its generator splices in sources and deps. gn never loads one (it is not a
# BUILD.gn and nothing imports it), so it is not damage to report or rewrite,
# but it can never parse, and counting it made every run name a file it could
# not repair beside the ones that really are broken.
TEMPLATE_FILE_RE = re.compile(r"(^|/)template_[^/]*\.gn$")
VENDOR_URL = "//third_party/rust/chromium_crates_io/vendor"
# How many paths a run names before counting the rest. The count is what a
# builder acts on; a list longer than a screen is not read at all.
SHOWN = 10
BAR_WIDTH = 34
# npm's spinner in the ASCII it falls back to where braille is not drawn,
# which is also the console this runs on most often.
SPINNER = "|/-\\"
SPIN_LIMIT = 56
SPIN_EVERY = 128
PREFIX = "==> gn-repair: "


class Progress:
    """The one line a run draws while it works, and nothing in a log.

    A terminal gets the animation and the summary; a redirected stream gets
    the summary only. Either way the run says the same thing at the end, so a
    build log still holds the counts, the sample of paths and the failures.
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


# ---------------------------------------------------------------------------
# GN parser (syntax check only; no evaluation)
# ---------------------------------------------------------------------------

class Tok:
    __slots__ = ("kind", "val", "line")

    def __init__(self, kind, val, line):
        self.kind, self.val, self.line = kind, val, line


TOKEN_RE = re.compile(r'''
 (?P<ws>[ \t\r]+)
|(?P<comment>\#[^\n]*)
|(?P<nl>\n)
|(?P<str>"(?:[^"\\\n]|\\.)*")
|(?P<int>-?[0-9]+)
|(?P<ident>[A-Za-z_][A-Za-z0-9_]*)
|(?P<op>==|!=|<=|>=|\+=|-=|=|&&|\|\||!|<|>|\+|-|[{}()\[\],.])
''', re.X)

KEYWORDS = {"if", "else", "foreach"}

_BUILTIN_ARITY = {
    "read_file": (2, 2),
    "exec_script": (2, 4),
    "rebase_path": (1, 3),
    "string_replace": (3, 4),
    "string_join": (2, 2),
    "string_split": (1, 2),
    "string_escape_bash": (1, 1),
    "filter_include": (2, 2),
    "filter_exclude": (2, 2),
    "substring": (3, 3),
    "split_lines": (1, 2),
    "getenv": (1, 1),
    "defined": (1, 1),
    "import": (1, 1),
    "print": (1, None),
    "assert": (1, 2),
}


def tokenize(text):
    toks = []
    line = 1
    i = 0
    while i < len(text):
        m = TOKEN_RE.match(text, i)
        if not m:
            raise SyntaxError("line %d: bad char %r" % (line, text[i]))
        kind = m.lastgroup
        val = m.group()
        if kind == "nl":
            line += 1
        if kind not in ("ws", "comment", "nl"):
            if kind == "str":
                toks.append(Tok("str", val, line))
            elif kind == "int":
                toks.append(Tok("int", val, line))
            elif kind == "ident":
                toks.append(Tok("ident", val, line))
            else:
                toks.append(Tok("op", val, line))
        i = m.end()
    return toks


class Parser:
    def __init__(self, toks):
        self.toks = toks
        self.i = 0

    def peek(self, k=0):
        j = self.i + k
        return self.toks[j] if j < len(self.toks) else Tok("eof", "", 10**9)

    def next(self):
        t = self.peek()
        self.i += 1
        return t

    def expect(self, val):
        t = self.peek()
        if not (t.kind == "op" and t.val == val):
            raise SyntaxError("line %d: expected %r, got %r" % (t.line, val, t.val))
        return self.next()

    def parse_file(self):
        while self.peek().kind != "eof":
            self.statement(top=True)

    def statement(self, top=False):
        t = self.peek()
        if t.kind == "ident":
            if t.val in KEYWORDS:
                return self.control()
            nxt = self.peek(1)
            if nxt.kind == "op" and nxt.val == "(":
                return self.call()
            return self.assign()
        raise SyntaxError("line %d: expected statement, got %r" % (t.line, t.val))

    def call(self):
        name = self.next()
        self.expect("(")
        n = [0]
        self.expr_list_until(")", n)
        self.expect(")")
        arity = _BUILTIN_ARITY.get(name.val)
        if arity:
            lo, hi = arity
            if n[0] < lo or (hi is not None and n[0] > hi):
                raise SyntaxError("line %d: %s called with %d args, expected %s"
                                  % (name.line, name.val, n[0], lo if lo == hi
                                     else "%d-%d" % (lo, hi)))
        if self.peek().kind == "op" and self.peek().val == "{":
            self.block()

    def control(self):
        t = self.next()
        if t.val == "if":
            self.expect("(")
            self.expr()
            self.expect(")")
            self.block()
            if self.peek().kind == "ident" and self.peek().val == "else":
                self.next()
                if self.peek().kind == "ident" and self.peek().val == "if":
                    self.control()
                else:
                    self.block()
        elif t.val == "foreach":
            self.expect("(")
            v = self.next()
            if v.kind != "ident":
                raise SyntaxError("line %d: bad foreach var" % v.line)
            self.expect(",")
            self.expr()
            self.expect(")")
            self.block()
        else:
            self.control()

    def block(self):
        self.expect("{")
        while not (self.peek().kind == "op" and self.peek().val == "}"):
            if self.peek().kind == "eof":
                raise SyntaxError("line %d: unexpected EOF in block" % self.peek().line)
            self.statement()
        self.expect("}")

    def assign(self):
        ident = self.next()
        self._lhs_accessors()
        t = self.peek()
        if not (t.kind == "op" and t.val in ("=", "+=", "-=")):
            raise SyntaxError("line %d: expected assignment operator, got %r"
                              % (t.line, t.val))
        self.next()
        self.expr()

    def _lhs_accessors(self):
        while True:
            if self.peek().kind == "op" and self.peek().val == ".":
                self.next()
                t = self.next()
                if t.kind != "ident":
                    raise SyntaxError("line %d: bad member name %r" % (t.line, t.val))
            elif self.peek().kind == "op" and self.peek().val == "[":
                self.next()
                self.expr()
                self.expect("]")
            else:
                return

    def expr(self):
        self.unary()
        while self.peek().kind == "op" and self.peek().val in (
                "==", "!=", "<=", ">=", "&&", "||", "+", "-", "<", ">"):
            self.next()
            self.unary()

    def unary(self):
        t = self.peek()
        if t.kind == "op" and t.val == "!":
            self.next()
            return self.unary()
        return self.primary()

    def primary(self):
        t = self.peek()
        if t.kind == "str" or t.kind == "int":
            self.next()
            self.accessors()
            return
        if t.kind == "ident":
            if t.val in KEYWORDS:
                self.control_no_block_needed()
                return
            nxt = self.peek(1)
            if nxt.kind == "op" and nxt.val == "(":
                self.call()
                self.accessors()
                return
            self.next()
            self.accessors()
            return
        if t.kind == "op" and t.val == "[":
            self.list()
            return
        if t.kind == "op" and t.val == "(":
            self.next()
            self.expr()
            self.expect(")")
            self.accessors()
            return
        if t.kind == "op" and t.val in ("+", "-"):
            self.next()
            self.unary()
            return
        if t.kind == "op" and t.val == "{":
            self.scope_literal()
            self.accessors()
            return
        raise SyntaxError("line %d: expected value, got %r" % (t.line, t.val))

    def scope_literal(self):
        self.expect("{")
        while not (self.peek().kind == "op" and self.peek().val == "}"):
            if self.peek().kind == "eof":
                raise SyntaxError("line %d: unexpected EOF in scope" % self.peek().line)
            self.statement()
        self.expect("}")

    def control_no_block_needed(self):
        t = self.next()
        if t.val == "if":
            self.expect("(")
            self.expr()
            self.expect(")")
            self.block()
            if self.peek().kind == "ident" and self.peek().val == "else":
                self.next()
                if self.peek().kind == "ident" and self.peek().val == "if":
                    self.control_no_block_needed()
                else:
                    self.block()
        else:
            self.block()

    def accessors(self):
        while True:
            if self.peek().kind == "op" and self.peek().val == ".":
                self.next()
                t = self.next()
                if t.kind != "ident":
                    raise SyntaxError("line %d: bad accessor %r" % (t.line, t.val))
            elif self.peek().kind == "op" and self.peek().val == "[":
                self.next()
                self.expr()
                self.expect("]")
            else:
                return

    def list(self):
        self.expect("[")
        while not (self.peek().kind == "op" and self.peek().val == "]"):
            if self.peek().kind == "eof":
                raise SyntaxError("line %d: unexpected EOF in list" % self.peek().line)
            if self.peek().kind == "op" and self.peek().val == ",":
                raise SyntaxError("line %d: stray comma in list" % self.peek().line)
            self.expr()
            if self.peek().kind == "op" and self.peek().val == ",":
                self.next()
            elif not (self.peek().kind == "op" and self.peek().val == "]"):
                t = self.peek()
                raise SyntaxError("line %d: expected , or ] in list, got %r"
                                  % (t.line, t.val))
        self.expect("]")

    def expr_list_until(self, closer, counter=None):
        while not (self.peek().kind == "op" and self.peek().val == closer):
            if self.peek().kind == "eof":
                raise SyntaxError("line %d: unexpected EOF in args" % self.peek().line)
            if self.peek().kind == "op" and self.peek().val == ",":
                raise SyntaxError("line %d: stray comma in args" % self.peek().line)
            self.expr()
            if counter is not None:
                counter[0] += 1
            if self.peek().kind == "op" and self.peek().val == ",":
                self.next()
            elif not (self.peek().kind == "op" and self.peek().val == closer):
                t = self.peek()
                raise SyntaxError("line %d: expected , or %s in args, got %r"
                                  % (t.line, closer, t.val))


def parses(text):
    try:
        Parser(tokenize(text)).parse_file()
        return True, None
    except SyntaxError as e:
        return False, str(e)


# ---------------------------------------------------------------------------
# Scanning
# ---------------------------------------------------------------------------

def iter_gn_files(root):
    """Every .gn/.gni under root, relative and in a stable order.

    Discovery, --check and the validation scan all walk through this, so they
    see the same files in the same order.
    """
    for dirpath, dirs, files in os.walk(root):
        dirs[:] = sorted(d for d in dirs if d not in (".git", "out"))
        for name in sorted(files):
            if name.endswith(".gn") or name.endswith(".gni"):
                rel = os.path.relpath(os.path.join(dirpath, name), root)
                rel = rel.replace(os.sep, "/")
                if TEMPLATE_FILE_RE.search(rel):
                    continue
                yield rel


def count_gn_files(root, match=None):
    """How many files inspect_many will classify, for the progress bar.

    Worth one extra walk: the walk is a fraction of a second against a parse
    of every file, and a bar needs a total to move against.
    """
    return sum(1 for rel in iter_gn_files(root)
               if match is None or match.match(rel))


def inspect_file(root, rel, chromium=None, ref=None, overlay=None,
                 rust_lists=True):
    """(read error, parse error, rust list keys) for one GN file.

    One read and one parse answer both questions, so the scans, --check and
    the discovery thread in repair() cannot disagree about a file.
    """
    path = os.path.join(root, rel)
    if overlay:
        alt = os.path.join(overlay, rel)
        if os.path.exists(alt):
            path = alt
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError as error:
        return "unreadable: %s" % error, None, []
    ok, err = parses(text)
    keys = []
    if rust_lists and RUST_FILE_RE.match(rel):
        # A file that no longer parses can still hold lists worth refilling,
        # so this runs whether or not the parse succeeded.
        lines = text.split("\n")
        short = incomplete_sources(root, lines)
        short_inputs = incomplete_inputs(root, lines)
        if empty_list_regions(lines) or short or short_inputs:
            up_text = upstream_show(chromium, ref, rel) \
                if chromium and ref else None
            found = set(rust_list_gaps(root, lines, up_text))
            if short:
                found.add("sources")
            if short_inputs:
                found.add("inputs")
            keys = sorted(found)
    return None, None if ok else err, keys


def _inspect_worker(root, rel, chromium, ref, overlay, rust_lists):
    """inspect_file for a process pool; its result must be picklable."""
    read_err, parse_err, keys = inspect_file(root, rel, chromium, ref, overlay,
                                             rust_lists)
    return rel, read_err, parse_err, keys


def inspect_many(root, chromium=None, ref=None, overlay=None, rust_lists=True,
                 procs=1, pool=None, match=None):
    """(rel, read error, parse error, keys) as each file is classified.

    `match` keeps the walk from even reading files the caller cannot use, and
    `procs` above one parses in a process pool: parsing is pure Python and
    holds the GIL, so processes are the only way to overlap it. A bounded
    window keeps the pool from running ahead of the caller, and results stream
    out one at a time so a repair can start before the walk ends. A pool owned
    here is shut down here; one passed in is the caller's to close.
    """
    rels = iter_gn_files(root)
    if match is not None:
        rels = (rel for rel in rels if match.match(rel))
    if procs <= 1:
        for rel in rels:
            read_err, parse_err, keys = inspect_file(root, rel, chromium, ref,
                                                    overlay, rust_lists)
            yield rel, read_err, parse_err, keys
        return
    own = pool is None
    if own:
        from concurrent.futures import ProcessPoolExecutor
        pool = ProcessPoolExecutor(max_workers=procs)
    pending = collections.deque()
    try:
        for rel in rels:
            pending.append(pool.submit(_inspect_worker, root, rel, chromium,
                                       ref, overlay, rust_lists))
            if len(pending) >= procs * 8:
                yield pending.popleft().result()
        while pending:
            yield pending.popleft().result()
    finally:
        if own:
            pool.shutdown()


DEFAULT_DISCOVERY_PROCS = min(4, os.cpu_count() or 1)


def new_pool(procs):
    """A process pool for the read-and-parse stage, or None to stay in here.

    Parsing is pure Python and holds the GIL, so processes are the only way to
    overlap it. A builder that cannot create one still gets its repair, just
    one file at a time, which is why this warns instead of failing.
    """
    if procs <= 1:
        return None
    from concurrent.futures import ProcessPoolExecutor
    try:
        return ProcessPoolExecutor(max_workers=procs)
    except (OSError, ImportError, NotImplementedError) as error:
        print("warning: no process pool (%s); classifying on one process"
              % error, file=sys.stderr)
        return None


def scan_tree(root, overlay=None, procs=1, pool=None, progress=None, total=0):
    """Parse every .gn/.gni under root; return {relpath: first error}."""
    broken = {}
    for number, (rel, read_err, parse_err, _keys) in enumerate(inspect_many(
            root, overlay=overlay, rust_lists=False, procs=procs,
            pool=pool), 1):
        if progress is not None and number % SPIN_EVERY == 0:
            progress.step(number, total, "scanning")
        if read_err:
            broken[rel] = read_err
        elif parse_err:
            broken[rel] = parse_err
    return broken


# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------

def upstream_show(chromium, ref, relpath):
    """Chromium's copy of relpath at ref, or None without a mirror."""
    if not chromium or not ref:
        return None
    proc = subprocess.run(
        ["git", "-C", chromium, "show", "%s:%s" % (ref, relpath)],
        capture_output=True, text=True)
    return proc.stdout if proc.returncode == 0 else None


def paths_exist(lumen, text):
    """True when every //... path referenced in text exists in the Lumen tree."""
    for p in re.findall(r'"(//[^"]+)"', text):
        if not os.path.exists(os.path.join(lumen, p[2:])):
            return False
    return True


def next_nonblank(lines, i):
    while i < len(lines) and lines[i].strip() == "":
        i += 1
    return i, (lines[i] if i < len(lines) else "")


# ---------------------------------------------------------------------------
# Import closure
# ---------------------------------------------------------------------------

IMPORT_RE = re.compile(r'\bimport\(\s*"([^"]+)"\s*\)')


def resolve_import_path(import_path, cur_rel):
    """Map an import() argument to a tree-relative path."""
    if import_path.startswith("//"):
        return import_path[2:]
    d = os.path.dirname(cur_rel)
    return os.path.normpath(os.path.join(d, import_path)) if d else import_path


def missing_imports(root, progress=None):
    """Return {missing relpath: [importer relpaths]} for every import() argument
    that does not exist locally. Import paths containing GN variables cannot
    be resolved statically and are skipped."""
    present = set()
    for dirpath, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in (".git", "out")]
        for f in files:
            if f.endswith(".gn") or f.endswith(".gni"):
                present.add(os.path.relpath(os.path.join(dirpath, f), root))
    missing = {}
    for number, rel in enumerate(sorted(present), 1):
        if progress is not None and number % SPIN_EVERY == 0:
            progress.spin("reading imports: %d/%d file(s)"
                          % (number, len(present)))
        try:
            with open(os.path.join(root, rel), encoding="utf-8",
                      errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        for ip in IMPORT_RE.findall(text):
            if "$" in ip:
                continue
            t = resolve_import_path(ip, rel)
            if t not in present:
                missing.setdefault(t, []).append(rel)
    return missing


def verify_imports(lumen, chromium, ref, progress):
    """Restore pruned importable GN files from upstream at ref.

    Files that upstream does not carry (DEPS-managed trees supplied by
    ci/resolve-deps.py at bootstrap, hook-generated files, dynamically built
    import paths) are reported, not guessed at; only file content that exists
    in the upstream tree is restored, and only when it parses. Returns 0:
    the report is the deliverable, the authoritative validation is GN itself
    at build time."""
    # The mirror is blobless, so an import file it has never fetched is a
    # server round trip of its own, and the pruner deleted them by the
    # thousand; the one-pack fetch covers them while the tree is walked.
    warm = start_blob_warm(chromium, ref)
    if warm.started:
        print(PREFIX + "fetching the mirror's source blobs in one pack "
              "(blob:limit=%s)" % WARM_BLOB_LIMIT, flush=True)
    try:
        missing = missing_imports(lumen, progress)
    finally:
        warm.finish()
    restores, deferred = [], {}
    progress.done()
    for rel in sorted(missing):
        up = upstream_show(chromium, ref, rel) if chromium and ref else None
        if up is not None and parses(up)[0]:
            dst = os.path.join(lumen, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "w", encoding="utf-8", newline="") as fh:
                fh.write(up)
            restores.append(rel)
        else:
            deferred[rel] = missing[rel]
    for rel, who in sorted(missing_imports(lumen).items()):
        if rel not in missing:
            deferred.setdefault(rel, who)
    for rel in sorted(restores)[:SHOWN]:
        print("restored import %s from upstream %s" % (rel, ref))
    if len(restores) > SHOWN:
        print("... and %d more import(s) restored" % (len(restores) - SHOWN))
    for rel in sorted(deferred)[:SHOWN]:
        print("deferred import %s (imported by %s): DEPS-managed, "
              "hook-generated, or dynamic" %
              (rel, ", ".join(deferred[rel][:4])))
    if len(deferred) > SHOWN:
        print("... and %d more import(s) deferred" % (len(deferred) - SHOWN))
    print("summary: %d missing imports, %d restored, %d deferred" %
          (len(missing), len(restores), len(deferred)))
    return 0


# ---------------------------------------------------------------------------
# gnrt-generated rust crate repair
# ---------------------------------------------------------------------------
# gnrt-generated rust crate repair
# ---------------------------------------------------------------------------

KEY_RE = re.compile(r"^  ([a-z_]+) =")
CONT_START = ('"', "[", "{")


def parse_crate_blocks(txt):
    """Split a gnrt BUILD.gn into ordered cargo_crate blocks: {key: [lines]}."""
    blocks = []
    cur = None
    key = None
    for line in txt.split("\n"):
        m = re.match(r'cargo_crate\("([^"]+)"\) \{', line)
        if m:
            cur = {}
            blocks.append(cur)
            key = None
            continue
        if cur is None:
            continue
        if line == "}":
            cur = None
            key = None
            continue
        m = KEY_RE.match(line)
        if m:
            key = m.group(1)
            cur[key] = [line]
            continue
        if key is not None and (not line or line.startswith(" ")):
            if line.strip():
                cur[key].append(line)
        else:
            key = None
    return blocks


def vendor_dir_for(lumen, lines, upto):
    vendor = os.path.join(lumen, VENDOR_URL[2:])
    block_start = 0
    for j in range(upto, -1, -1):
        if re.match(r'cargo_crate\("', lines[j]):
            block_start = j
            break
    block_end = len(lines)
    for j in range(upto, len(lines)):
        if lines[j] == "}":
            block_end = j
            break
    name = epoch = None
    for j in range(block_start, block_end):
        m = re.match(r'\s*cargo_pkg_name = "(.*?)"', lines[j])
        if m:
            name = m.group(1)
            break
    for j in range(block_start, block_end):
        m = re.match(r'\s*epoch = "(.*?)"', lines[j])
        if m:
            epoch = m.group(1)
            break
    if not name:
        return None
    fallback = None
    for d in sorted(os.listdir(vendor)):
        if "-v" not in d:
            continue
        stem, suf = d.rsplit("-v", 1)
        if stem.replace("_", "-") == name.replace("_", "-"):
            if epoch is None or suf == epoch.replace(".", "_"):
                return d
            if fallback is None:
                fallback = d
    return fallback


def walk_vendor_src(vendor, vdir):
    """gnrt sources = .rs files under <vendor>/<vdir>/src/, sorted by path."""
    out = []
    for dirpath, dirnames, filenames in os.walk(os.path.join(vendor, vdir, "src")):
        dirnames.sort()
        for fn in sorted(filenames):
            if os.path.splitext(fn)[1] == ".rs":
                rel = os.path.relpath(os.path.join(dirpath, fn), vendor)
                out.append("%s/%s" % (VENDOR_URL, rel.replace(os.sep, "/")))
    return sorted(out)


def walk_vendor_inputs(vendor, vdir):
    """The non-.rs files under <vendor>/<vdir>/src/, sorted.

    This is one half of the offline `inputs` fallback. gnrt emits a crate's
    inputs from `extra_input_roots`, which is `src` for the crates that have
    one, so the vendored tree holds the same list the mirror would:
    cxxbridge-cmd's `include_str!` headers are all here. The mirror is read
    first, but a build with no network must still declare them, because rustc
    reads those files either way and rustc_wrapper.py fails the target on
    every one GN never declared. The other half is walk_vendor_includes.
    """
    if not vdir:
        return []
    out = []
    for dirpath, dirnames, filenames in os.walk(os.path.join(vendor, vdir, "src")):
        dirnames.sort()
        for fn in sorted(filenames):
            if os.path.splitext(fn)[1] == ".rs":
                continue
            rel = os.path.relpath(os.path.join(dirpath, fn), vendor)
            out.append("%s/%s" % (VENDOR_URL, rel.replace(os.sep, "/")))
    return sorted(out)


INCLUDE_RE = re.compile(r'include(_str|_bytes)?!\(\s*"([^"]+)"\s*\)')


def walk_vendor_includes(vendor, vdir):
    """The files a crate's sources read from beside src/ with `include*!`.

    `extra_input_roots` is not always `src`: read-fonts declares `../generated`
    and `../data/generated`, and gnrt therefore names every file there as an
    input, which is what lets rustc_wrapper.py accept the paths rustc's
    depfile reports. Those roots leave no marker in the vendor tree, so they
    are recovered from the crate's own sources: an `include!("...")`,
    `include_str!("...")` or `include_bytes!("...")` path, resolved against
    the file holding it, is a file rustc reads. flate2's `include_str!` of
    `../README.md` is the input that failed the build when only `include!` was
    understood. A target already under `src/` is in `sources` or the src/
    half of the fallback, and only targets that stay inside the crate and
    exist in this checkout are declared, so a feature-gated include and a
    path that leads out of the crate are never guessed at.
    """
    if not vdir:
        return []
    crate = os.path.normpath(os.path.join(vendor, vdir))
    src = os.path.join(crate, "src")
    pending = []
    for dirpath, dirnames, filenames in os.walk(src):
        dirnames.sort()
        for fn in sorted(filenames):
            if fn.endswith(".rs"):
                pending.append(os.path.join(dirpath, fn))
    found = set()
    while pending:
        path = pending.pop()
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        for _kind, ref in INCLUDE_RE.findall(text):
            target = os.path.normpath(os.path.join(os.path.dirname(path), ref))
            if target in found or not os.path.isfile(target):
                continue
            if not target.startswith(crate + os.sep) or \
                    target.startswith(src + os.sep):
                continue
            found.add(target)
            if target.endswith(".rs"):
                pending.append(target)
    out = []
    for target in sorted(found):
        rel = os.path.relpath(target, vendor)
        out.append("%s/%s" % (VENDOR_URL, rel.replace(os.sep, "/")))
    return out


def derive_value_lines(lumen, key, vdir):
    """Value line(s) for crate_root/build_*; the caller keeps the `key =` line."""
    vendor = os.path.join(lumen, VENDOR_URL[2:])
    if key == "crate_root":
        root = os.path.join(vdir, "src/lib.rs")
        if not os.path.exists(os.path.join(vendor, root)):
            found = None
            for dp, _dns, fns in os.walk(os.path.join(vendor, vdir, "src")):
                for fn in sorted(fns):
                    if fn == "lib.rs":
                        found = os.path.relpath(os.path.join(dp, fn), vendor)
                        break
                if found:
                    break
            if not found:
                raise RuntimeError("no lib.rs in %s" % vdir)
            root = found
        return ['      "%s/%s"' % (VENDOR_URL, root.replace(os.sep, "/"))]
    if key in ("build_root", "build_sources", "build_script_inputs"):
        if not os.path.exists(os.path.join(vendor, vdir, "build.rs")):
            raise RuntimeError("no build.rs in %s" % vdir)
        target = {"build_root": "      \"%s/%s/build.rs\"",
                  "build_sources": "      [ \"%s/%s/build.rs\" ]",
                  "build_script_inputs": "      [ \"%s/%s/src/../build.rs\" ]"}[key]
        return [target % (VENDOR_URL, vdir)]
    raise RuntimeError("no derivation for key %s" % key)


def crate_entries(lumen, key, vdir, upval):
    """The value lines an emptied gnrt `sources`/`inputs` list should hold.

    `sources` are the vendored crate's own .rs files. `inputs` come from the
    upstream mirror's list, because gnrt emits them from `extra_input_roots`;
    with no mirror to read they come from those same roots in the vendor tree --
    every non-.rs file under `src/`, plus every file the sources `include!`
    from the roots beside it -- so a build without network still declares what
    rustc reads. An entry is kept only when the path it names exists in this
    checkout, since a declared-but-absent input stops `gn gen`, while a missing
    one is named by rustc_wrapper.py at build time instead of being guessed at.
    """
    vendor = os.path.join(lumen, VENDOR_URL[2:])
    if key == "sources":
        return ['    "%s",' % e for e in walk_vendor_src(vendor, vdir)]
    entries = []
    for p in re.findall(r'"(//[^"]+)"', "\n".join(upval or [])):
        if os.path.exists(os.path.join(lumen, p[2:])):
            entries.append('    "%s",' % p)
    if not entries:
        entries = ['    "%s",' % e for e in sorted(
            set(walk_vendor_inputs(vendor, vdir)) |
            set(walk_vendor_includes(vendor, vdir)))]
    return entries


def cargo_toml_value(lumen, vdir, key):
    cargo = os.path.join(lumen, VENDOR_URL[2:], vdir, "Cargo.toml")
    if not os.path.exists(cargo):
        return None
    in_pkg = False
    pending_list = None
    out = None
    with open(cargo, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if pending_list is not None:
                if "]" in line:
                    pending_list += re.findall(r'"([^"]*)"', line.split("]")[0])
                    out = pending_list
                    pending_list = None
                else:
                    pending_list += re.findall(r'"([^"]*)"', line)
                continue
            if line.strip().startswith("["):
                in_pkg = line.strip() == "[package]"
                continue
            if not in_pkg:
                continue
            m = re.match(r'%s = "(.*)"\s*$' % key, line)
            if m:
                out = m.group(1)
                continue
            m = re.match(r'%s = \[(.*)\]\s*$' % key, line)
            if m:
                out = re.findall(r'"([^"]*)"', m.group(1))
                continue
            m = re.match(r'%s = \[\s*$' % key, line)
            if m:
                pending_list = []
    return out


PKG_META_KEYS = {
    "cargo_pkg_description": "description",
    "cargo_pkg_repository": "repository",
    "cargo_pkg_authors": "authors",
}


def corrupt_regions(lines):
    """(key, start, end) assignments whose value line(s) the pruner deleted."""
    n = len(lines)
    i = 0
    while i < n:
        m = re.match(r"^  ([a-z_]+) =\s*$", lines[i])
        if m:
            _j, nxt = next_nonblank(lines, i + 1)
            if not nxt.lstrip().startswith(CONT_START):
                yield (m.group(1), i, i + 1)
                i += 1
                continue
        i += 1


def empty_list_regions(lines):
    """(key, start, end) for rust crate `sources`/`inputs` lists emptied to [].

    Both shapes the pruner leaves behind: the value lines deleted between the
    brackets, and the whole list collapsed to one `key = []` line. Neither
    breaks parsing, which is why scan_tree never reports them.
    """
    regions = []
    for i, line in enumerate(lines):
        m = re.match(r"^  (sources|inputs) = \[\]\s*$", line)
        if m:
            regions.append((m.group(1), i, i + 1))
            continue
        m = re.match(r"^  (sources|inputs) = \[\s*$", line)
        if m:
            _j, nxt = next_nonblank(lines, i + 1)
            if nxt.strip() == "]":
                regions.append((m.group(1), i, _j + 1))
    return regions


def block_of(lines, upto):
    return len(re.findall(r'cargo_crate\("',
                          "".join(l + "\n" for l in lines[:upto]))) - 1


SRC_ENTRY_RE = re.compile(r'^\s*"(//[^"]+)",?\s*$')


def source_list_spans(lines):
    """(start, end) span of each `sources = [ ... ]` list that holds paths.

    start is the `sources = [` line, end the line after `]`. A list the pruner
    emptied is left to empty_list_regions, which replaces it wholesale.
    """
    spans = []
    for i, line in enumerate(lines):
        if not re.match(r"^  sources = \[\s*$", line):
            continue
        for j in range(i + 1, len(lines)):
            if lines[j].strip() == "]":
                if any(SRC_ENTRY_RE.match(l) for l in lines[i + 1:j]):
                    spans.append((i, j + 1))
                break
    return spans


def incomplete_sources(lumen, lines):
    """(start, end, missing entries) for source lists short of the vendor tree.

    A KibaOS patch generated from a smaller vendored crate -- or lines the
    pruner removed without emptying the list -- leaves a `sources` list that
    parses, keeps its crate root, and still names fewer files than the crate
    holds. Nothing before rustc_wrapper.py notices: rustc follows the `mod`
    declarations from the crate root to files GN never declared and the target
    fails there. The vendored crate's own src/ tree is the authority on what
    the list should hold, so every `.rs` it has and the list does not name is
    added at its sorted position.
    """
    found = []
    vendor = os.path.join(lumen, VENDOR_URL[2:])
    for s, e in source_list_spans(lines):
        have = set(m.group(1) for m in
                   (SRC_ENTRY_RE.match(l) for l in lines[s + 1:e - 1]) if m)
        vdir = vendor_dir_for(lumen, lines, s)
        if not vdir:
            continue
        missing = [w for w in walk_vendor_src(vendor, vdir) if w not in have]
        if missing:
            found.append((s, e, missing))
    return found


INPUT_LIST_RE = re.compile(r'^  inputs =[ \t]*(.*)$')
INPUT_ENTRY_RE = re.compile(r'"([^"]+)"')


def input_list_spans(lines):
    """(start, end, entries, inline) for each `inputs` list holding paths.

    Both shapes gnrt writes are covered: a list on one line, which the pruner
    left holding a single entry when it deleted the rest, and a list opened
    after `inputs =` that closes on a later line, including the one where the
    brackets share a continuation line.
    """
    spans = []
    for i, line in enumerate(lines):
        m = INPUT_LIST_RE.match(line)
        if not m:
            continue
        rest = m.group(1)
        if "]" in rest:
            entries = INPUT_ENTRY_RE.findall(rest.split("]")[0])
            if entries:
                spans.append((i, i + 1, entries, True))
            continue
        body = ""
        end = None
        for j in range(i + 1, len(lines)):
            body += lines[j] + "\n"
            if "]" in lines[j]:
                end = j + 1
                break
        if end is None:
            continue
        entries = INPUT_ENTRY_RE.findall(body.split("]")[0])
        if entries:
            spans.append((i, end, entries, False))
    return spans


def incomplete_inputs(lumen, lines):
    """(start, end, missing entries, existing entries, inline) for short inputs.

    A KibaOS patch generated from an older crate, or the pruner collapsing a
    list to the entries it did not delete, leaves an `inputs` list that parses
    and names some of the files rustc reads while missing others. skrifa's
    one-line list named generated_autohint_styles.rs but not the README its
    lib.rs include_str!s; flate2's README failed the build the same way once
    its whole list was emptied, and a short list fails it without any other
    sign, because only rustc_wrapper.py ever reads the depfile. The vendored
    crate is the authority here too: the non-.rs files under its src/ tree are
    what `extra_input_roots` names, and the files its sources include from the
    roots beside src/ are the rest.
    """
    found = []
    vendor = os.path.join(lumen, VENDOR_URL[2:])
    for s, e, existing, inline in input_list_spans(lines):
        vdir = vendor_dir_for(lumen, lines, s)
        if not vdir:
            continue
        have = set(os.path.normpath(entry) for entry in existing)
        want = [entry for entry in sorted(
            set(walk_vendor_inputs(vendor, vdir)) |
            set(walk_vendor_includes(vendor, vdir)))
            if os.path.normpath(entry) not in have]
        if want:
            found.append((s, e, want, existing, inline))
    return found


def rust_list_gaps(lumen, lines, up_text):
    """{key: value lines} for emptied lists that this tree can refill."""
    up_blocks = parse_crate_blocks(up_text) if up_text else []
    gaps = {}
    for key, s, _e in empty_list_regions(lines):
        idx = block_of(lines, s)
        upval = None
        if up_blocks and idx < len(up_blocks):
            upval = up_blocks[idx].get(key)
        vdir = vendor_dir_for(lumen, lines, s)
        if key == "sources" and not vdir:
            continue
        entries = crate_entries(lumen, key, vdir, upval)
        if entries:
            gaps[key] = entries
    return gaps


def scan_rust_lists(lumen, chromium=None, ref=None, overlay=None, procs=1,
                    pool=None, progress=None):
    """{relpath: [key, ...]} for rust crate lists that can be refilled.

    These files parse, so scan_tree cannot see them; they fail at compile time
    in rustc_wrapper.py instead. Both shapes are found: a list the pruner
    emptied, and a list that still names some files but not every `.rs` in the
    vendored crate. Only lists with something derivable are reported, so a
    crate whose upstream `inputs` are empty stays quiet.
    """
    found = {}
    seen = 0
    for rel, _read_err, _parse_err, keys in inspect_many(
            lumen, chromium, ref, overlay, procs=procs, pool=pool,
            match=RUST_FILE_RE):
        seen += 1
        if progress is not None and seen % SPIN_EVERY == 0:
            progress.spin("checking rust crate lists: %d file(s), %d to "
                          "refill" % (seen, len(found)))
        if keys:
            found[rel] = keys
    return found


def repair_rust_file(lumen, relpath, up_text):
    vendor = os.path.join(lumen, VENDOR_URL[2:])
    path = os.path.join(lumen, relpath)
    with open(path, encoding="utf-8", errors="replace") as fh:
        lines = fh.read().split("\n")
    up_blocks = parse_crate_blocks(up_text) if up_text else []

    repairs = {}
    regions = list(corrupt_regions(lines)) + list(empty_list_regions(lines))
    for key, s, e in sorted(regions, key=lambda r: r[1]):
        idx = block_of(lines, s)
        upval = None
        if up_blocks and idx < len(up_blocks):
            upval = up_blocks[idx].get(key)
        if key in ("sources", "inputs"):
            vdir = vendor_dir_for(lumen, lines, s)
            if key == "sources" and not vdir:
                raise RuntimeError("no vendor dir for key=%s (block %d)"
                                   % (key, idx))
            entries = crate_entries(lumen, key, vdir, upval)
            if not entries:
                if key == "sources":
                    raise RuntimeError("no .rs sources in %s" % vdir)
                continue
            if e > s + 1:
                repairs[s] = (e, [lines[s]] + entries + [lines[e - 1]])
            else:
                repairs[s] = (e, [lines[s].replace("[]", "[", 1)] + entries +
                               ["  ]"])
            continue
        if upval and len(upval) > 1 and paths_exist(lumen, "\n".join(upval[1:])):
            repairs[s] = (e, [lines[s]] + upval[1:])
            continue
        if key == "crate_root" and upval and len(upval) > 1:
            val = "\n".join(upval[1:])
            p = re.search(r'"(//[^"]+)"', val)
            if p and os.path.exists(os.path.join(lumen, p.group(1)[2:])):
                repairs[s] = (e, [lines[s]] + upval[1:])
                continue
        vdir = vendor_dir_for(lumen, lines, s)
        if not vdir:
            raise RuntimeError("no vendor dir for key=%s (block %d)" % (key, idx))
        if key in ("crate_root", "build_root", "build_sources",
                   "build_script_inputs"):
            repl = [lines[s]] + derive_value_lines(lumen, key, vdir)
            if e > s + 1:
                repl.append(lines[e - 1])
            repairs[s] = (e, repl)
        elif key in PKG_META_KEYS:
            val = cargo_toml_value(lumen, vdir, PKG_META_KEYS[key])
            if val is None:
                raise RuntimeError("no Cargo.toml value for %s" % key)
            text = ", ".join(val) if PKG_META_KEYS[key] == "authors" else val
            repairs[s] = (e, [lines[s], '      "%s"' % text.replace('"', '\\"')])
        else:
            raise RuntimeError("unknown corrupt key %s" % key)

    # A list that survived with some of its entries still needs the rest: the
    # existing lines stay where they are and each missing entry goes in at the
    # sorted position gnrt would have written it, so a second run changes
    # nothing.
    for s, e, entries in incomplete_sources(lumen, lines):
        if s in repairs:
            continue
        body = list(lines[s + 1:e - 1])
        for entry in entries:
            pos = len(body)
            for k, line in enumerate(body):
                m = SRC_ENTRY_RE.match(line)
                if m and m.group(1) > entry:
                    pos = k
                    break
            body.insert(pos, '    "%s",' % entry)
        repairs[s] = (e, [lines[s]] + body + [lines[e - 1]])

    # The same completion for `inputs`: a list the pruner left with one entry
    # is short of the headers and READMEs the crate reads, and only the files
    # rustc opened at build time would ever say so. A one-line list is
    # expanded; a multi-line one keeps its lines and gains the missing entry
    # at its sorted position.
    for s, e, entries, existing, inline in incomplete_inputs(lumen, lines):
        if s in repairs:
            continue
        if inline:
            body = ['    "%s",' % entry
                    for entry in sorted(set(existing) | set(entries))]
            repairs[s] = (e, ["  inputs = ["] + body + ["  ]"])
            continue
        body = list(lines[s + 1:e - 1])
        for entry in entries:
            pos = len(body)
            for k, line in enumerate(body):
                m = SRC_ENTRY_RE.match(line)
                if m and m.group(1) > entry:
                    pos = k
                    break
            body.insert(pos, '    "%s",' % entry)
        repairs[s] = (e, [lines[s]] + body + [lines[e - 1]])

    out = lines
    for s in sorted(repairs, reverse=True):
        e, repl = repairs[s]
        out[s:e] = repl
    return "\n".join(out), len(repairs)


# ---------------------------------------------------------------------------
# Generic repair: aligned against upstream, parse-gated passes
# ---------------------------------------------------------------------------

BARE_KEY_RE = re.compile(r"^(\s*)([a-z_][a-z0-9_]*)\s*=\s*$")


# Values the pruner stripped from Lumen-authored (not upstream) lines, where
# no upstream counterpart exists to align against.
HAND_FIXES = {
    "third_party/android_sdk/BUILD.gn": {
        "api_versions_xml_path =":
            'api_versions_xml_path =\n'
            '        "//third_party/android_system_sdk/cipd/api-versions_system.xml"',
    },
}


def apply_hand_fixes(relpath, lines):
    fixes = HAND_FIXES.get(relpath)
    if not fixes:
        return lines, 0
    out, n = [], 0
    for line in lines:
        stripped = line.strip()
        if stripped in fixes:
            parts = fixes[stripped].split("\n")
            indent = line[:len(line) - len(line.lstrip())]
            out.append(indent + parts[0])
            out.extend(parts[1:])
            n += 1
        else:
            out.append(line)
    return out, n


def corrupt_constructs(lines, err_msg=None):
    """(start, end) line windows around corruption in an arbitrary .gn file.

    Empty-list sites are listed only opportunistically: they parse fine, so
    they are adopted only when the upstream entries all exist locally.
    """
    constructs = []
    n = len(lines)
    i = 0
    while i < n:
        m = BARE_KEY_RE.match(lines[i].rstrip())
        if m:
            _j, nxt = next_nonblank(lines, i + 1)
            if not nxt.lstrip().startswith(CONT_START):
                constructs.append((i, i + 1, True))
                i += 1
                continue
        m2 = re.match(r"^(\s*)([a-z_][a-z0-9_]*) = \[\s*$", lines[i].rstrip())
        if m2:
            _j, nxt = next_nonblank(lines, i + 1)
            if nxt.lstrip() == "]":
                constructs.append((i, _j + 1, False))
                i += 1
                continue
        i += 1
    if err_msg:
        m = re.match(r"line (\d+): (\w+) called with (\d+) args", err_msg)
        if m:
            err0 = int(m.group(1)) - 1
            constructs.append((max(err0 - 1, 0), err0 + 3, True))
    return constructs


def window_repair(lumen_lines, up_lines, indices):
    """Adopt upstream lines only in the construct windows. True = fragile."""
    sm = difflib.SequenceMatcher(None, lumen_lines, up_lines, autojunk=False)
    out = []
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        fragile = any(ws <= i1 <= we for ws, we, _ in indices if we > ws) or \
                  any(ws < i2 and we > ws for ws, we, force in indices
                      if not force)
        if tag == "equal" or tag == "delete" or (tag == "replace" and not any(
                ws <= i1 <= we for ws, we, force in indices if force)):
            out.extend(lumen_lines[i1:i2])
        elif tag == "replace" and any(ws < i2 and we > ws for ws, we, _ in indices):
            out.extend(up_lines[j1:j2])
        elif tag == "insert" and fragile:
            out.extend(up_lines[j1:j2])
        else:
            out.extend(lumen_lines[i1:i2])
    return "\n".join(out)


def strict_repair(lumen, lumen_lines, up_lines):
    sm = difflib.SequenceMatcher(None, lumen_lines, up_lines, autojunk=False)
    out = []
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == "equal" or tag in ("delete", "replace"):
            out.extend(lumen_lines[i1:i2])
        elif paths_exist(lumen, "\n".join(up_lines[j1:j2])):
            out.extend(up_lines[j1:j2])
        else:
            out.extend(lumen_lines[i1:i2])
    return "\n".join(out)


def relaxed_repair(lumen_lines, up_lines, err_line):
    """Adopt every insert within +-6 aligned lines of a parse error."""
    sm = difflib.SequenceMatcher(None, lumen_lines, up_lines, autojunk=False)
    out = []
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        near = i1 - 6 <= err_line <= i2 + 6
        if tag in ("insert", "replace") and near:
            out.extend(up_lines[j1:j2])
        elif tag == "insert":
            out.extend(lumen_lines[i1:i2])
        else:
            out.extend(lumen_lines[i1:i2])
    return "\n".join(out)


def repair_generic_file(lumen, relpath, up_text, err_msg=None):
    path = os.path.join(lumen, relpath)
    with open(path, encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    lumen_lines = text.split("\n")
    up_lines = up_text.split("\n")

    fixed, n = apply_hand_fixes(relpath, lumen_lines)
    if n:
        ok, _ = parses("\n".join(fixed))
        if ok:
            return "\n".join(fixed), "hand fix"

    candidate = strict_repair(lumen, lumen_lines, up_lines)
    ok, _ = parses(candidate)
    if ok:
        return candidate, "aligned (verified local paths only)"

    constructs = corrupt_constructs(lumen_lines, err_msg)
    if constructs:
        candidate = window_repair(lumen_lines, up_lines, constructs)
        ok, err = parses(candidate)
        if ok:
            return candidate, "restored around corrupt constructs"

    err0 = None
    if err_msg:
        m = re.match(r"line (\d+):", err_msg)
        if m:
            err0 = int(m.group(1)) - 1
    if err0 is not None:
        candidate = relaxed_repair(lumen_lines, up_lines, err0)
        ok, _ = parses(candidate)
        if ok:
            return candidate, "restored near parse error (paths unverified)"
    raise RuntimeError("alignment could not restore a parseable file")


# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------

def check_only(lumen, overlay=None, chromium=None, ref=None, procs=1,
               progress=None):
    # The mirror is blobless, so every GN file it has never fetched is a
    # server round trip of its own; the one-pack fetch covers the whole tree,
    # and the walk that counts the files runs while the pack arrives.
    warm = start_blob_warm(chromium, ref)
    if warm.started:
        print(PREFIX + "fetching the mirror's source blobs in one pack "
              "(blob:limit=%s)" % WARM_BLOB_LIMIT, flush=True)
    total = count_gn_files(lumen)
    warm.finish()
    pool = new_pool(procs)
    try:
        broken = scan_tree(lumen, overlay, procs, pool, progress, total)
        progress.done()
        pruned = scan_rust_lists(lumen, chromium, ref, overlay, procs, pool,
                                 progress)
    finally:
        if pool is not None:
            pool.shutdown()
    progress.done()
    # The paths are a sample of the counts: a file the pruner broke is silent
    # until gn or rustc reaches it, and the log is read for the first failure.
    for rel in sorted(broken)[:SHOWN]:
        print("BROKEN %s: %s" % (rel, broken[rel]))
    if len(broken) > SHOWN:
        print("... and %d more broken file(s)" % (len(broken) - SHOWN))
    for rel in sorted(pruned)[:SHOWN]:
        print("INCOMPLETE %s: %s list(s) can be refilled"
              % (rel, ", ".join(pruned[rel])))
    if len(pruned) > SHOWN:
        print("... and %d more file(s) with incomplete rust lists"
              % (len(pruned) - SHOWN))
    print("%d broken, %d with incomplete rust lists" % (len(broken), len(pruned)))
    return 1 if broken or pruned else 0


DEFAULT_JOBS = min(8, os.cpu_count() or 1)


def repair_one(lumen, rel, err_msg, chromium, ref, out_dir, apply):
    """Repair one file; (status, note) with nothing written to the console.

    Status is "repaired", "unchanged" or "skipped"; a RuntimeError is raised
    for the caller to record as "unrepaired". Each call reads and writes only
    its own file, so any number of them can run at once.
    """
    if RUST_FILE_RE.match(rel):
        up_text = upstream_show(chromium, ref, rel)
        new_text, n = repair_rust_file(lumen, rel, up_text)
        note = "%d sites" % n
    else:
        up_text = upstream_show(chromium, ref, rel)
        if up_text is None:
            # In a checkout being built in place there is no mirror to align
            # against; the caller's gn run is the referee for that file, so
            # report it and leave it exactly as found instead of stopping a
            # build it would otherwise finish.
            if apply and not (chromium and ref):
                return "skipped", "broken, and no chromium mirror to align against"
            raise RuntimeError("no upstream counterpart at %s" % ref)
        new_text, note = repair_generic_file(lumen, rel, up_text, err_msg)
    ok, err = parses(new_text)
    if not ok:
        raise RuntimeError("repair still invalid: %s" % err)
    dest = os.path.join(lumen, rel) if apply else os.path.join(out_dir, rel)
    try:
        with open(dest, encoding="utf-8", errors="replace") as fh:
            if fh.read() == new_text:
                return "unchanged", note
    except OSError:
        pass
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "w", encoding="utf-8") as fh:
        fh.write(new_text)
    return "repaired", note


def repair(lumen, chromium, ref, out_dir=None, apply=False, jobs=DEFAULT_JOBS,
           procs=1, progress=None):
    """Repair into out_dir for the caller to overlay, or in place with apply.

    Discovery and repair run on separate threads: one thread walks the tree and
    classifies each file as it reaches it, handing findings to `jobs` workers
    that repair them while the walk is still going. The pool that `procs`
    describes is built here, before any thread starts, so a forking start
    method never duplicates a process that already has threads. A repair
    touches only its own file, so the result does not depend on how the two
    sides interleave, only on how long the pass takes.
    """
    # The mirror is blobless, so every GN file it has never fetched is a
    # server round trip of its own; the one-pack fetch covers the whole tree,
    # and the walk that counts the files runs while the pack arrives.
    warm = start_blob_warm(chromium, ref)
    if warm.started:
        print(PREFIX + "fetching the mirror's source blobs in one pack "
              "(blob:limit=%s)" % WARM_BLOB_LIMIT, flush=True)
    total = count_gn_files(lumen)
    warm.finish()
    pool = new_pool(procs)
    findings = queue.Queue(maxsize=max(2, jobs * 2))
    lock = threading.Lock()
    repaired, unrepaired, skipped = [], [], []
    done = object()
    discovery_error = []

    def say(text):
        with lock:
            print(text)

    def discover():
        broken = pruned = 0
        try:
            for number, (rel, read_err, parse_err, keys) in enumerate(
                    inspect_many(lumen, chromium, ref, procs=procs,
                                 pool=pool), 1):
                if progress is not None and number % SPIN_EVERY == 0:
                    progress.step(number, total,
                                 "checking: %d repaired" % len(repaired))
                err = read_err or parse_err
                if not err and not keys:
                    continue
                if err:
                    broken += 1
                if keys:
                    pruned += 1
                findings.put((rel, err))
        except BaseException as error:  # a failed walk must not hang workers
            discovery_error.append(error)
        finally:
            if progress is not None:
                progress.done()
            say("scanned: %d broken files, %d with incomplete rust lists"
                % (broken, pruned))
            for _ in range(jobs):
                findings.put(done)

    def worker():
        # Workers record no lines of their own: with a thousand findings they
        # are the wall of text this exists to remove, and the main thread
        # names what failed once every worker has stopped.
        while True:
            item = findings.get()
            if item is done:
                return
            rel, err_msg = item
            try:
                status, note = repair_one(lumen, rel, err_msg, chromium, ref,
                                          out_dir, apply)
            except RuntimeError as error:
                status, note = "unrepaired", str(error)
            except Exception as error:  # a worker never drops a file silently
                status, note = "unrepaired", "%s: %s" % (type(error).__name__,
                                                          error)
            with lock:
                if status == "skipped":
                    skipped.append((rel, note))
                elif status == "unrepaired":
                    unrepaired.append((rel, note))
                else:
                    repaired.append(rel)

    scanner = threading.Thread(target=discover, name="repair-discovery",
                               daemon=True)
    workers = [threading.Thread(target=worker, name="repair-worker-%d" % i,
                                daemon=True) for i in range(jobs)]
    scanner.start()
    for thread in workers:
        thread.start()
    scanner.join()
    for thread in workers:
        thread.join()
    progress.done()
    if discovery_error:
        print("error: discovery stopped: %s" % discovery_error[0],
              file=sys.stderr)
        if pool is not None:
            pool.shutdown()
        return 2

    for rel, note in skipped[:SHOWN]:
        print("SKIPPED %s: %s" % (rel, note))
    if len(skipped) > SHOWN:
        print("... and %d more skipped file(s)" % (len(skipped) - SHOWN))
    for rel, note in unrepaired[:SHOWN]:
        print("UNREPAIRED %s: %s" % (rel, note))
    if len(unrepaired) > SHOWN:
        print("... and %d more unrepaired file(s)" % (len(unrepaired) - SHOWN))

    overlay = None if apply else out_dir
    remaining = scan_tree(lumen, overlay, procs, pool, progress, total)
    progress.done()
    # A file skipped above is reported, not repaired: without a mirror it is
    # gn's to reject, so it must not fail a build that would otherwise finish.
    for rel, _note in skipped:
        remaining.pop(rel, None)
    for rel, keys in scan_rust_lists(lumen, chromium, ref, overlay, procs,
                                     pool, progress).items():
        remaining.setdefault(rel, "emptied %s lists" % ", ".join(keys))
    progress.done()
    if pool is not None:
        pool.shutdown()
    print("summary: %d repaired, %d unrepaired, %d skipped, "
          "%d files still broken"
          % (len(repaired), len(unrepaired), len(skipped), len(remaining)))
    for rel in sorted(remaining)[:SHOWN]:
        print("STILL BROKEN %s: %s" % (rel, remaining[rel]))
    if len(remaining) > SHOWN:
        print("... and %d more file(s) still broken"
              % (len(remaining) - SHOWN))
    return 0 if not remaining else 2


def main():
    ap = argparse.ArgumentParser(description="Repair pruner-stripped GN files")
    ap.add_argument("--lumen", required=True, help="Lumen checkout root")
    ap.add_argument("--chromium", help="chromium mirror checkout (git)")
    ap.add_argument("--ref", help="chromium ref (e.g. pins/chromium.sha)")
    ap.add_argument("--out", help="directory receiving repaired files")
    ap.add_argument("--apply", action="store_true",
                    help="write the repairs back into --lumen in place "
                         "instead of --out (what the package build runs "
                         "before ninja; sources need no chromium mirror)")
    ap.add_argument("--check", action="store_true",
                    help="only scan and report broken files and incomplete "
                         "rust crate lists")
    ap.add_argument("--overlay", help="validation overlay for --check")
    ap.add_argument("--discovery-procs", type=int,
                    default=DEFAULT_DISCOVERY_PROCS,
                    help="processes that classify files during a repair or a "
                         "check (default: %d; parsing holds the GIL, so "
                         "processes, not threads, are what overlap it; 1 "
                         "classifies in this process)"
                         % DEFAULT_DISCOVERY_PROCS)
    ap.add_argument("--jobs", type=int, default=DEFAULT_JOBS,
                    help="repair threads: discovery walks the tree on a "
                         "thread of its own and this many workers repair what "
                         "it finds (default: %d)" % DEFAULT_JOBS)
    ap.add_argument("--verify-imports", action="store_true",
                    help="restore import() targets deleted by the pruner "
                         "(needs --chromium and --ref; DEPS-managed paths "
                         "are reported instead of restored)")
    args = ap.parse_args()

    if args.jobs < 1:
        ap.error("--jobs must be at least 1")
    if args.discovery_procs < 1:
        ap.error("--discovery-procs must be at least 1")
    if args.verify_imports:
        for req in ("chromium", "ref"):
            if not getattr(args, req):
                ap.error("--%s is required with --verify-imports" % req)
        sys.exit(verify_imports(args.lumen, args.chromium, args.ref,
                               Progress()))
    if args.check:
        sys.exit(check_only(args.lumen, args.overlay, args.chromium, args.ref,
                            args.discovery_procs, Progress()))
    if args.apply and args.out:
        ap.error("--apply and --out are mutually exclusive")
    if bool(args.chromium) != bool(args.ref):
        ap.error("--chromium and --ref must be given together")
    if not args.apply and not args.out:
        ap.error("--out or --apply is required without --check")
    sys.exit(repair(args.lumen, args.chromium, args.ref, args.out, args.apply,
                    args.jobs, args.discovery_procs, Progress()))


if __name__ == "__main__":
    main()
