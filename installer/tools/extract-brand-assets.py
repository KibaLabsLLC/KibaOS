#!/usr/bin/env python3
"""Cut the installer's artwork out of the brand pictures in this repository.

The mark and the logotype the installer draws are not files of their own
anywhere, so they are cut from the brand art this repository owns rather than
redrawn, because a redrawn logo is a second logo and the two diverge the first
time either is touched.

  `kibaos-mark.png` is the ribbon `A` from `assets/system/IMG_1068.png`, the
  picture that carries the mark on its own. The page it was drawn on is keyed
  out to alpha and the edge pixels are de-matted against it, so the mark sits
  on the installer's aurora instead of on a white square.

  `kibaos-wordmark.png` is the `KibaOS` logotype from the lockup at the left
  of `assets/system/2EC1F865-D3F0-462C-AEB5-4C9961BCE227.png`, the wide brand
  banner. It is carried as an ink mask: white, with alpha carrying the stroke
  coverage. The installer paints it in whichever theme colour the surface
  behind it calls for, which a flat-coloured copy could not do. The banner's
  ground is a pale gradient, so it is estimated per row; a single threshold
  leaves a faint rectangle behind the word, and two percent of white across a
  500-pixel box is invisible as a pixel and plainly visible as a block.

Neither picture is a design file: no plate-and-wordmark logo exists in this
repository or in any of the Kiba Labs repositories. These two cuts are the
brand art as it is published, and the artwork in the tree is always exactly
what this file produces from it.

Run it to regenerate.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import os
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", ".."))
#: The mark on its own: the ribbon `A` on a white page.
MARK_SOURCE = os.path.join(ROOT, "assets", "system", "IMG_1068.png")
#: The wide brand banner. Its left side carries the lockup: the mark, then the
#: logotype.
LOCKUP_SOURCE = os.path.join(ROOT, "assets", "system",
                             "2EC1F865-D3F0-462C-AEB5-4C9961BCE227.png")
OUT_DIR = os.path.join(ROOT, "installer", "assets")

MARK_SIZE = 512
#: Everything below this share of the ramp is the page, not the logotype.
INK_FLOOR = 0.16
#: The least contrast a row must hold before it is treated as containing ink.
MIN_ROW_SPAN = 0.06
#: The logotype is the darkest ink in the banner. Nothing else there is navy:
#: the mark is periwinkle, the tagline and the pills are lighter still.
LOGOTYPE_INK = 0.26
#: The part of the banner the logotype can be in. The card's own wave and the
#: mark are left of the first fifth, the mascot is right of the middle, and
#: the wordmark is the only navy thing between them.
LOGOTYPE_BAND = (0.20, 0.50)
#: A row belongs to the logotype when it holds at least this many navy
#: samples: enough to skip the antialiased fringe of the tagline below it.
LOGOTYPE_ROW = 20


def luminance(colour) -> float:
    r, g, b = colour[0], colour[1], colour[2]
    return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0


def extract_mark(source):
    """The ribbon `A`, with the page it was drawn on taken away.

    The picture is white page and one flat periwinkle fill, so the page can be
    keyed by luminance: coverage is how far a pixel has come down from the
    page towards the fill, measured against the darkest pixel of the fill
    itself rather than against black, which would make every solid pixel of
    the mark half transparent.
    """
    from PIL import Image

    px = source.load()
    width, height = source.size

    inked = [
        (x, y) for y in range(height) for x in range(width)
        if px[x, y][3] > 8 and luminance(px[x, y]) < 0.90
    ]
    if not inked:
        raise SystemExit("extract-brand-assets: the mark picture holds no ink")

    xs = [point[0] for point in inked]
    ys = [point[1] for point in inked]
    left, top = min(xs), min(ys)
    right, bottom = max(xs) + 1, max(ys) + 1
    page = luminance(px[left, top]) if luminance(px[left, top]) > 0.90 else 1.0
    deepest = min(luminance(px[x, y]) for x, y in inked)

    crop = Image.new("RGBA", (right - left, bottom - top), (0, 0, 0, 0))
    out = crop.load()
    span = page - deepest
    for y in range(top, bottom):
        for x in range(left, right):
            colour = px[x, y]
            coverage = (page - luminance(colour)) / span
            if coverage <= 0.0:
                continue
            coverage = min(1.0, coverage)
            # De-matted against the page: what is left of the pixel is the
            # fill colour at full strength, so a half-covered edge pixel does
            # not carry a white fringe onto a dark surface.
            ink = tuple(
                max(0, min(255, int(round((colour[i] - (1.0 - coverage) * 255) / coverage))))
                for i in range(3)
            )
            out[x - left, y - top] = (*ink, int(round(coverage * 255)))

    # Squared by padding, never by stretching. The shape is wider than it is
    # tall, and the code that draws it treats the asset as a square box.
    edge = max(crop.size)
    square = Image.new("RGBA", (edge, edge), (0, 0, 0, 0))
    square.paste(crop, ((edge - crop.width) // 2, (edge - crop.height) // 2))
    return square.resize((MARK_SIZE, MARK_SIZE), Image.LANCZOS)


def locate_logotype(source):
    """The box the `KibaOS` logotype occupies in the banner.

    Found rather than typed, because a fixed box measured against today's
    picture cuts the wrong thing the first time the banner is redrawn. The
    logotype is lettering, so it is the one tall band of rows in the lockup's
    part of the banner that is dense with navy: a tagline row is thin, a pill
    row is thinner, and the mark is not navy at all.
    """
    px = source.load()
    width, height = source.size
    left_limit = int(width * LOGOTYPE_BAND[0])
    right_limit = int(width * LOGOTYPE_BAND[1])

    density = [
        sum(1 for x in range(left_limit, right_limit)
            if luminance(px[x, y]) < LOGOTYPE_INK)
        for y in range(height)
    ]
    runs = []
    start = None
    for y, count in enumerate(density):
        if count >= LOGOTYPE_ROW and start is None:
            start = y
        elif count < LOGOTYPE_ROW and start is not None:
            runs.append((start, y))
            start = None
    if start is not None:
        runs.append((start, height))

    tall = [run for run in runs if run[1] - run[0] >= height * 0.05]
    if not tall:
        raise SystemExit("extract-brand-assets: no logotype found in the banner")
    top, bottom = max(tall, key=lambda run: run[1] - run[0])
    # Back out to where the ink actually stops. The density bar skips the
    # last rows of the round letters, and a crop that stops there shaves the
    # bottom off the `O` and the `S`.
    while top > 0 and density[top - 1] > 0:
        top -= 1
    while bottom < height and density[bottom] > 0:
        bottom += 1

    columns = [
        x for x in range(left_limit, right_limit)
        if any(luminance(px[x, y]) < LOGOTYPE_INK for y in range(top, bottom, 2))
    ]
    if not columns:
        raise SystemExit("extract-brand-assets: the logotype band holds no ink")
    wide = columns[-1] - columns[0] + 1
    aspect = wide / (bottom - top)
    if not 2.0 <= aspect <= 8.0:
        raise SystemExit(
            "extract-brand-assets: the logotype band is shaped wrong "
            f"({wide}x{bottom - top}); the banner has changed")
    return columns[0], top, columns[-1] + 1, bottom


def extract_wordmark(source):
    """The logotype, as coverage rather than as colour."""
    from PIL import Image

    left, top, right, bottom = locate_logotype(source)
    band = source.crop((left, top, right, bottom))
    bw, bh = band.size
    bp = band.load()

    rows = []
    for y in range(bh):
        values = sorted(luminance(bp[x, y]) for x in range(bw))
        rows.append((values[int(len(values) * 0.92)], values[int(len(values) * 0.02)]))
    # One ink level across the whole logotype, so stroke weight stays even.
    inked = [row[1] for row in rows if row[0] - row[1] >= MIN_ROW_SPAN]
    if not inked:
        raise SystemExit("extract-brand-assets: the logotype keyed out to nothing")
    ink = sorted(inked)[len(inked) // 2]

    out = Image.new("RGBA", (bw, bh), (255, 255, 255, 0))
    op = out.load()
    for y in range(bh):
        ground = rows[y][0]
        # A row of bare page has almost no spread between its darkest and
        # lightest pixel. Scaling that spread up to full range turns paper
        # grain into solid ink, so a row with nothing in it stays empty.
        if ground - rows[y][1] < MIN_ROW_SPAN:
            continue
        span = ground - ink
        for x in range(bw):
            alpha = (ground - luminance(bp[x, y])) / span
            if alpha < INK_FLOOR:
                alpha = 0.0
            else:
                alpha = min(1.0, (alpha - INK_FLOOR) / (1.0 - INK_FLOOR))
            op[x, y] = (255, 255, 255, int(round(alpha * 255)))
    box = out.getbbox()
    if box is None:
        raise SystemExit("extract-brand-assets: the wordmark keyed out to nothing")
    return out.crop(box)


def encode(image) -> bytes:
    buffer = io.BytesIO()
    # No timestamp chunk, so two runs of this file are byte-identical and the
    # check mode compares content rather than when it ran.
    image.save(buffer, format="PNG", optimize=True)
    return buffer.getvalue()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true",
                        help="exit non-zero if the tree differs from a fresh extraction")
    args = parser.parse_args()

    try:
        from PIL import Image
    except ImportError:
        print("extract-brand-assets: Pillow is required to cut the artwork",
              file=sys.stderr)
        return 0 if args.check else 1
    for source in (MARK_SOURCE, LOCKUP_SOURCE):
        if not os.path.exists(source):
            print(f"extract-brand-assets: {source} is missing", file=sys.stderr)
            return 1

    targets = {
        "kibaos-mark.png": encode(extract_mark(Image.open(MARK_SOURCE).convert("RGBA"))),
        "kibaos-wordmark.png": encode(
            extract_wordmark(Image.open(LOCKUP_SOURCE).convert("RGB"))),
    }

    os.makedirs(OUT_DIR, exist_ok=True)
    stale = []
    for name, content in targets.items():
        path = os.path.join(OUT_DIR, name)
        current = open(path, "rb").read() if os.path.exists(path) else None
        if current == content:
            continue
        if args.check:
            stale.append(name)
        else:
            with open(path, "wb") as handle:
                handle.write(content)
    if stale:
        print("extract-brand-assets: out of date: " + ", ".join(stale), file=sys.stderr)
        return 1
    if not args.check:
        for name, content in targets.items():
            digest = hashlib.sha256(content).hexdigest()[:12]
            print(f"extract-brand-assets: {name}  {len(content):>7} bytes  {digest}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
