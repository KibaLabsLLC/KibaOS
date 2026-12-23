#!/usr/bin/env python3
"""Generate the KibaOS installer's design tokens from the brand artwork.

This is a Material 3 tonal system, built the way Material 3 builds one: key
colours become tonal palettes, tonal palettes become roles, roles become the
only colours any widget is allowed to name. What it is not is Google's code.
Material 3's reference implementation derives tones in HCT, a CAM16-based
space with no public GTK binding; this derives them in OKLCh against a real
CIELAB lightness solve, which is a documented approximation and not the same
algorithm. Everything downstream - the role mapping, the shape scale, the
state-layer opacities, the type scale - follows the published Material 3
specification.

The key colours are measured from the artwork in `installer/assets` rather
than typed in from memory. The mark is a blue ribbon `A`, and the wordmark
beside it is the same blue taken down to a navy ink. That one hue, and the
navy shade of it, are what the interface is built from: the primary ramp is
the mark's blue, the secondary and neutral ramps carry the ink's tint, and the
tertiary accent steps a documented distance round the wheel so a finished
step never reads as the brand colour itself. The artwork carries one colour,
so a second accent cannot be measured out of it; it is stated as a rule here
instead of being sampled from a picture that does not contain it.

Run it to regenerate; `installer/tests/test-gui-theme.sh` fails if the
committed output and a fresh generation disagree, so the tokens in the tree
are always the tokens this file produces.
"""

from __future__ import annotations

import argparse
import math
import os
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", ".."))

#: The mark that ships, and the picture the wordmark's ink is measured from.
#: The shipped `kibaos-wordmark.png` is an alpha mask with no colour left in
#: it, so the navy has to be read from the artwork it was cut from.
MARK = os.path.join(ROOT, "installer", "assets", "kibaos-mark.png")
LOCKUP = os.path.join(ROOT, "assets", "system",
                      "2EC1F865-D3F0-462C-AEB5-4C9961BCE227.png")

# --------------------------------------------------------------------------
# Colour science
# --------------------------------------------------------------------------


def srgb_to_linear(c: float) -> float:
    return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4


def linear_to_srgb(c: float) -> float:
    return c * 12.92 if c <= 0.0031308 else 1.055 * (c ** (1 / 2.4)) - 0.055


def rgb_to_oklab(r: float, g: float, b: float) -> tuple[float, float, float]:
    lr, lg, lb = srgb_to_linear(r), srgb_to_linear(g), srgb_to_linear(b)
    l = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb
    m = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb
    s = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb
    l_, m_, s_ = l ** (1 / 3), m ** (1 / 3), s ** (1 / 3)
    return (
        0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
        1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
        0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_,
    )


def oklab_to_rgb(L: float, a: float, b: float) -> tuple[float, float, float]:
    l_ = L + 0.3963377774 * a + 0.2158037573 * b
    m_ = L - 0.1055613458 * a - 0.0638541728 * b
    s_ = L - 0.0894841775 * a - 1.2914855480 * b
    l, m, s = l_ ** 3, m_ ** 3, s_ ** 3
    return (
        linear_to_srgb(+4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
        linear_to_srgb(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
        linear_to_srgb(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s),
    )


def rgb_to_lstar(r: float, g: float, b: float) -> float:
    """CIELAB L*, which is what a Material 3 tone number actually means."""
    lr, lg, lb = srgb_to_linear(r), srgb_to_linear(g), srgb_to_linear(b)
    y = 0.2126729 * lr + 0.7151522 * lg + 0.0721750 * lb
    e = 216 / 24389
    return 116 * (y ** (1 / 3)) - 16 if y > e else (24389 / 27) * y


def in_gamut(rgb: tuple[float, float, float], tol: float = 1e-4) -> bool:
    return all(-tol <= c <= 1 + tol for c in rgb)


def oklch_to_rgb(L: float, C: float, h_deg: float) -> tuple[float, float, float]:
    h = math.radians(h_deg)
    return oklab_to_rgb(L, C * math.cos(h), C * math.sin(h))


def solve_oklab_l(target_lstar: float, C: float, h: float) -> float:
    """The OKLab lightness whose rendered colour has the requested L*.

    Bisection rather than a formula: OKLab L and CIELAB L* are both monotonic
    in luminance but are not the same curve, and at high chroma the rendered
    L* also depends on hue. Solving numerically keeps the tone numbers
    meaning what Material 3 says they mean.
    """
    lo, hi = 0.0, 1.0
    for _ in range(48):
        mid = (lo + hi) / 2
        rgb = oklch_to_rgb(mid, C, h)
        clamped = tuple(min(1.0, max(0.0, c)) for c in rgb)
        if rgb_to_lstar(*clamped) < target_lstar:
            lo = mid
        else:
            hi = mid
    return (lo + hi) / 2


def tone(hue: float, chroma: float, t: float) -> str:
    """One tone of a tonal palette, gamut-mapped by reducing chroma.

    Material 3 keeps hue and tone and gives up chroma when a colour will not
    fit in the display gamut, because a shifted hue reads as a different
    colour while a duller one reads as the same colour. Same rule here.
    """
    if t <= 0:
        return "#000000"
    if t >= 100:
        return "#ffffff"
    c = chroma
    while c > 0.0005:
        L = solve_oklab_l(t, c, hue)
        rgb = oklch_to_rgb(L, c, hue)
        if in_gamut(rgb):
            return "#%02x%02x%02x" % tuple(
                round(min(1.0, max(0.0, v)) * 255) for v in rgb
            )
        c -= 0.002
    L = solve_oklab_l(t, 0.0, hue)
    rgb = oklch_to_rgb(L, 0.0, hue)
    return "#%02x%02x%02x" % tuple(round(min(1.0, max(0.0, v)) * 255) for v in rgb)


def contrast(fg: str, bg: str) -> float:
    def lum(hexstr: str) -> float:
        r, g, b = (int(hexstr[i : i + 2], 16) / 255 for i in (1, 3, 5))
        lr, lg, lb = srgb_to_linear(r), srgb_to_linear(g), srgb_to_linear(b)
        return 0.2126 * lr + 0.7152 * lg + 0.0722 * lb

    a, b = lum(fg), lum(bg)
    lo, hi = min(a, b), max(a, b)
    return (hi + 0.05) / (lo + 0.05)


# --------------------------------------------------------------------------
# Key colours, measured from the logo
# --------------------------------------------------------------------------


def measure_brand() -> dict[str, tuple[float, float]]:
    """Hue and chroma of the mark's ink and of the wordmark's ink.

    Falls back to the values this file measured when it was written if Pillow
    or the artwork is unavailable, so the generator still runs on a machine
    that only has the source tree. The fallback is the artwork's own measured
    pixels, so both paths derive the same palette; the theme test checks the
    committed ramps against whichever path the host can take.
    """
    # These are the exact pixels `sample_mark` and `sample_ink` return from the
    # artwork the tree carries, not an approximation of them: Pillow averages
    # the ribbon to #517fdb and reads the logotype's commonest dark tone as
    # #001048. Held to the artwork, so a machine without Pillow derives the
    # same ramps as the one that wrote the tokens rather than a palette close
    # to them that fails the hue check on a different ink blue.
    samples = {
        # the ribbon mark, and the KibaOS lockup's navy, as the shipped
        # artwork measures them: sample_mark gives (81, 127, 219) and
        # sample_ink gives (0, 16, 72)

        "mark": (0x51, 0x7F, 0xDB),
        "ink": (0x00, 0x10, 0x48),
    }
    try:
        from PIL import Image  # noqa: PLC0415
    except ImportError:
        pass
    else:
        if os.path.exists(MARK) and os.path.exists(LOCKUP):
            samples = {
                "mark": sample_mark(Image.open(MARK).convert("RGBA")),
                "ink": sample_ink(Image.open(LOCKUP).convert("RGB")),
            }
    out = {}
    for name, (r, g, b) in samples.items():
        L, a, bb = rgb_to_oklab(r / 255, g / 255, b / 255)
        out[name] = (math.degrees(math.atan2(bb, a)) % 360, math.hypot(a, bb))
    return out


def sample_mark(im) -> tuple[int, int, int]:
    """The mark's own colour: its inked pixels, averaged.

    The cut keeps the page's transparency and de-mats the white behind the
    ribbon, so the inked pixels are the ribbon and nothing else. Near-white
    pixels are skipped in case a future cut leaves a little of the page.
    """
    px = im.load()
    w, h = im.size
    total = [0, 0, 0]
    count = 0
    for y in range(h):
        for x in range(w):
            r, g, b, a = px[x, y]
            if a > 200 and (r + g + b) / 3 < 235:
                total[0] += r
                total[1] += g
                total[2] += b
                count += 1
    if not count:
        raise SystemExit("generate-theme: the mark has no inked pixels")
    return tuple(v // count for v in total)  # type: ignore[return-value]


def sample_ink(im) -> tuple[int, int, int]:
    """The wordmark's ink: the commonest dark, coloured tone in the lockup.

    Dark rather than merely chromatic, because the card the lockup sits on is
    too: the logotype is the only thing there that is both dark and coloured.
    """
    px = im.load()
    w, h = im.size
    counts: dict[tuple[int, int, int], int] = {}
    for y in range(0, h, 2):
        for x in range(0, w, 2):
            r, g, b = px[x, y]
            if (r + g + b) / 3 > 90:
                continue
            _L, a, bb = rgb_to_oklab(r / 255, g / 255, b / 255)
            if math.hypot(a, bb) < 0.04:
                continue
            key = (r // 8 * 8, g // 8 * 8, b // 8 * 8)
            counts[key] = counts.get(key, 0) + 1
    if not counts:
        raise SystemExit("generate-theme: the lockup has no ink to measure")
    return max(counts.items(), key=lambda item: item[1])[0]


# --------------------------------------------------------------------------
# Tonal palettes and roles
# --------------------------------------------------------------------------

#: Tone stops Material 3 reads from a palette, including the extended stops
#: the surface-container roles need.
#: 8, 15 and 25 are here for the desktop rather than for the installer: the
#: ChromeOS neutral and secondary ramps read stops nothing else does, and a
#: stop this generator cannot produce is a build that stops with
#: "Cannot find color cros.ref.secondary12".
TONES = [0, 4, 6, 8, 10, 12, 15, 17, 20, 22, 24, 25, 30, 40, 50, 60, 70, 80,
         87, 90, 92, 94, 95, 96, 98, 99, 100]


#: How far the tertiary accent steps round from the mark's hue.
#:
#: The artwork is one blue, so there is no second hue in it to sample. A state
#: accent drawn in the brand colour is not a state accent, so the distance is
#: a stated rule rather than a measurement dressed up as one. 72 degrees keeps
#: the mark blue and the accent a teal that cannot be mistaken for it at any
#: tone the interface uses.
TERTIARY_OFFSET = -72.0


def build_palettes() -> dict[str, dict[int, str]]:
    brand = measure_brand()
    mark_h, mark_c = brand["mark"]
    ink_h, _ = brand["ink"]

    # The mark's blue carries enough chroma to be a key colour on its own.
    # The ink is the same hue taken down to a navy, so it tints the quiet
    # ramps without introducing a second colour the artwork does not have.
    return {
        "primary": ramp(mark_h, max(0.13, mark_c)),
        "secondary": ramp(ink_h, 0.045),
        "tertiary": ramp((mark_h + TERTIARY_OFFSET) % 360, 0.085),
        "neutral": ramp(ink_h, 0.010),
        "neutral_variant": ramp(ink_h, 0.022),
        "error": ramp(27.0, 0.170),
        # The three sparkle ramps, which upstream ChromeOS derives from the
        # wallpaper and this product derives from the mark, because the mark
        # is what it is themed on. Upstream sets its analog about sixty
        # degrees off the primary at a lower chroma, its complement opposite,
        # and its muted at the primary hue with most of the colour taken out;
        # the same three relationships, made off our own primary.
        #
        # Analog goes clockwise, to the violet side. Anticlockwise from the
        # mark's blue lands on the tertiary teal, and a decorative accent in
        # the colour that means "done" is a lie on a decorative surface.
        #
        # The complement is opposite, tilted twenty degrees further so it does
        # not sit on the warning hue at 78. A decorative wash and a caution in
        # the same colour is the failure this whole table exists to avoid.
        "sparkle_analog": ramp((mark_h + 45.0) % 360, 0.115),
        "sparkle_complement": ramp((mark_h + 200.0) % 360, 0.075),
        "sparkle_muted": ramp(mark_h, 0.050),
        # A green, for the one thing the desktop needs and the mark does not
        # contain. Every other ramp here is measured off the artwork; this one
        # is chosen, and it is chosen rather than aliased for the same reason
        # `warning` is: a success drawn in the same colour as an ordinary
        # accent is not a success. Hue 148 is far enough from the aqua
        # tertiary at hue 227 that the two never read as the same thing, and
        # its chroma is held below the accent's so it reads as a state rather
        # than as a brand colour.
        "success": ramp(148.0, 0.095),
        # Amber, and its own ramp rather than an alias. `warning` used to point
        # at `secondary`, which is the plate hue at chroma 0.045: a slate grey.
        # A caution drawn in the same colour as ordinary chrome is not a
        # caution. Warm enough to read as one, and far enough from `error` at
        # hue 27 that the two are never confused.
        "warning": ramp(78.0, 0.140),
    }


def ramp(hue: float, chroma: float) -> dict[int, str]:
    return {t: tone(hue, chroma, t) for t in TONES}


#: How far a high contrast scheme pushes each role, as tone substitutions.
#:
#: Not a filter over the existing scheme, and not "the dark one but more".
#: The current design separates surfaces by two or three tones and leans on
#: that difference to say what is a card and what is behind it. Two or three
#: tones is exactly what stops being visible at high contrast, so the answer
#: is not to darken the same relationships, it is to stop relying on them: the
#: ground goes to the end of the ramp, the text goes to the other end, and
#: every container gets an outline that is doing the work the tone difference
#: used to do.
HIGH_CONTRAST_LIGHT = {
    "surface": 100, "on_surface": 0,
    "surface_dim": 96, "surface_bright": 100,
    "surface_container_lowest": 100, "surface_container_low": 100,
    "surface_container": 98, "surface_container_high": 96,
    "surface_container_highest": 94,
    "surface_variant": 96, "on_surface_variant": 0,
    "outline": 0, "outline_variant": 20,
}
HIGH_CONTRAST_DARK = {
    "surface": 0, "on_surface": 100,
    "surface_dim": 0, "surface_bright": 12,
    "surface_container_lowest": 0, "surface_container_low": 4,
    "surface_container": 6, "surface_container_high": 10,
    "surface_container_highest": 12,
    "surface_variant": 6, "on_surface_variant": 100,
    "outline": 100, "outline_variant": 80,
}


def oled(scheme: dict[str, str], p: dict[str, dict[int, str]]) -> dict[str, str]:
    """The dark scheme with the ground actually switched off.

    An OLED pixel at #000000 is not dark, it is unlit: no power and infinite
    contrast. The dark scheme's ground is `#121318`, which is a pixel that is
    on and pretending. On a laptop panel that is the difference between a
    backdrop and a hole in the front of the machine, and it is most of the
    screen for the ten minutes of an install.

    Only the grounds move. The containers stay separated from each other so a
    card is still findable, and every accent is untouched, because an OLED
    scheme that also restyles the brand is two changes wearing one name.
    """
    N = p["neutral"]
    out = dict(scheme)
    out["surface"] = "#000000"
    out["surface_dim"] = "#000000"
    out["surface_container_lowest"] = "#000000"
    # The cards lift off the black rather than sinking into it, which is the
    # one thing a true black ground makes harder rather than easier.
    out["surface_container_low"] = N[6]
    out["surface_container"] = N[10]
    out["surface_container_high"] = N[12]
    out["surface_container_highest"] = N[17]
    out["scrim"] = "#000000"
    return out


def high_contrast(scheme: dict[str, str], p: dict[str, dict[int, str]],
                  dark: bool) -> dict[str, str]:
    """The same roles, pushed to the ends of their ramps.

    The accent families move too, but only as far as they have to: an accent
    that is pushed all the way to the end of its ramp stops being that accent
    and the product loses the one thing that made it recognisable. Tone 20 and
    tone 90 are far enough to clear 7:1 against the new grounds while still
    being lilac, plate and aqua.
    """
    out = dict(scheme)
    N, NV = p["neutral"], p["neutral_variant"]
    table = HIGH_CONTRAST_DARK if dark else HIGH_CONTRAST_LIGHT
    for role, tone_value in table.items():
        ramp = NV if role in ("surface_variant", "on_surface_variant",
                              "outline", "outline_variant") else N
        out[role] = ramp[tone_value]
    accent_on = 90 if dark else 20
    container = 20 if dark else 90
    on_container = 90 if dark else 20
    for family, key in (("primary", "primary"), ("secondary", "secondary"),
                        ("tertiary", "tertiary"), ("error", "error"),
                        ("warning", "warning")):
        ramp = p[family]
        out[key] = ramp[accent_on]
        out[f"on_{key}"] = ramp[0 if dark else 100]
        out[f"{key}_container"] = ramp[container]
        out[f"on_{key}_container"] = ramp[on_container]
    out["danger_surface"] = p["error"][10 if dark else 96]
    out["on_danger_surface"] = p["error"][90 if dark else 10]
    return out


def roles(p: dict[str, dict[int, str]], dark: bool) -> dict[str, str]:
    """The Material 3 colour roles, light and dark, as published."""
    P, S, T, N, NV, E, W = (
        p["primary"], p["secondary"], p["tertiary"],
        p["neutral"], p["neutral_variant"], p["error"], p["warning"],
    )
    if not dark:
        return {
            "primary": P[40], "on_primary": P[100],
            "primary_container": P[90], "on_primary_container": P[10],
            "secondary": S[40], "on_secondary": S[100],
            "secondary_container": S[90], "on_secondary_container": S[10],
            "tertiary": T[40], "on_tertiary": T[100],
            "tertiary_container": T[90], "on_tertiary_container": T[10],
            "error": E[40], "on_error": E[100],
            "error_container": E[90], "on_error_container": E[10],
            "danger_surface": E[96], "on_danger_surface": E[10],
            "warning": W[40], "on_warning": W[100],
            "warning_container": W[90], "on_warning_container": W[10],
            "surface": N[98], "on_surface": N[10],
            "surface_dim": N[87], "surface_bright": N[98],
            "surface_container_lowest": N[100], "surface_container_low": N[96],
            "surface_container": N[94], "surface_container_high": N[92],
            "surface_container_highest": N[90],
            "surface_variant": NV[90], "on_surface_variant": NV[30],
            "outline": NV[50], "outline_variant": NV[80],
            "inverse_surface": N[20], "inverse_on_surface": N[95],
            "inverse_primary": P[80],
            "scrim": N[0], "shadow": N[0],
        }
    return {
        "primary": P[80], "on_primary": P[20],
        "primary_container": P[30], "on_primary_container": P[90],
        "secondary": S[80], "on_secondary": S[20],
        "secondary_container": S[30], "on_secondary_container": S[90],
        "tertiary": T[80], "on_tertiary": T[20],
        "tertiary_container": T[30], "on_tertiary_container": T[90],
        "error": E[80], "on_error": E[20],
        "error_container": E[30], "on_error_container": E[90],
        "danger_surface": E[12], "on_danger_surface": E[90],
        "warning": W[80], "on_warning": W[20],
        "warning_container": W[30], "on_warning_container": W[90],
        "surface": N[6], "on_surface": N[90],
        "surface_dim": N[6], "surface_bright": N[24],
        "surface_container_lowest": N[4], "surface_container_low": N[10],
        "surface_container": N[12], "surface_container_high": N[17],
        "surface_container_highest": N[22],
        "surface_variant": NV[30], "on_surface_variant": NV[80],
        "outline": NV[60], "outline_variant": NV[30],
        "inverse_surface": N[90], "inverse_on_surface": N[20],
        "inverse_primary": P[40],
        "scrim": N[0], "shadow": N[0],
    }


#: Foreground/background pairs that must stay legible. Checked by the theme
#: test in both schemes rather than trusted because Material 3 says so: the
#: palettes here are generated from brand hues, and a generated palette can
#: put a role somewhere the specification never anticipated.
CONTRAST_PAIRS = [
    ("on_surface", "surface", 7.0),
    ("on_surface_variant", "surface", 4.5),
    ("on_surface", "surface_container", 7.0),
    ("on_surface", "surface_container_high", 7.0),
    ("on_surface_variant", "surface_container", 4.5),
    ("on_primary", "primary", 4.5),
    ("on_primary_container", "primary_container", 4.5),
    ("on_secondary_container", "secondary_container", 4.5),
    ("on_tertiary_container", "tertiary_container", 4.5),
    ("on_error", "error", 4.5),
    ("on_error_container", "error_container", 4.5),
    # The gate's ground carries the four facts somebody checks against the
    # sticker on their drive, so it is held to the body-text floor, not the
    # container one.
    ("on_danger_surface", "danger_surface", 7.0),
    ("inverse_on_surface", "inverse_surface", 4.5),
    ("outline", "surface", 3.0),
    ("primary", "surface", 3.0),
    ("error", "surface", 3.0),
]

#: Material 3 shape scale, state-layer opacities and elevation, verbatim.
SHAPE = {"none": 0, "xs": 4, "sm": 8, "md": 12, "lg": 16, "xl": 28, "full": 999}
STATE = {"hover": 0.08, "focus": 0.10, "pressed": 0.10, "dragged": 0.16,
         "disabled_content": 0.38, "disabled_container": 0.12}

#: Material 3 type scale. The families are the two the image carries: the
#: system sans for prose, and a mono for machine facts. The mono is not a
#: flourish - disk serials, device paths and the erase token are read by a
#: person who has to match them against a label on hardware, and a face that
#: separates 0 from O and 1 from l is the difference between confirming the
#: right disk and confirming a different one.
TYPE = {
    # size, weight, tracking (px), line height (multiple of size)
    #
    # This began as the Material 3 spec table and is no longer it, in three
    # ways that are the whole difference between a page that reads as a
    # settings screen and one that reads as a product.
    #
    # Tracking is zero or negative. M3 sets positive tracking on body and
    # label sizes, which is a convention built around Roboto and is the single
    # loudest tell that a page was laid out from someone else's spec. Large
    # text gets negative tracking here, the way large text has always wanted
    # it: the bigger the type, the more air there already is between letters.
    #
    # Headings carry weight. Everything in the M3 table above title size is
    # regular, and a 24px regular heading over 14px regular body is a
    # hierarchy expressed in size alone. The image ships Adwaita Sans as a
    # variable font, so 600 costs nothing and is the difference between a
    # heading and a big sentence.
    #
    # Body text is a size larger than the spec and set with real leading. This
    # is read from a desk chair, once, by someone deciding whether to erase a
    # disk.
    "display_large": (59, 700, -1.7, 1.06),
    "display_medium": (46, 700, -1.2, 1.10),
    "display_small": (37, 700, -0.8, 1.14),
    "headline_large": (33, 700, -0.7, 1.18),
    "headline_medium": (29, 700, -0.6, 1.20),
    "headline_small": (25, 700, -0.5, 1.24),
    "title_large": (22, 600, -0.2, 1.32),
    "title_medium": (18, 600, -0.1, 1.36),
    "title_small": (15, 500, 0.0, 1.40),
    "body_large": (17, 400, 0.0, 1.55),
    "body_medium": (15, 400, 0.0, 1.55),
    "body_small": (13, 400, 0.0, 1.50),
    "label_large": (14, 500, 0.0, 1.32),
    "label_medium": (12, 500, 0.0, 1.32),
    "label_small": (11, 500, 0.2, 1.32),
}


def rgba(hexstr: str, alpha: float) -> str:
    r, g, b = (int(hexstr[i : i + 2], 16) for i in (1, 3, 5))
    return f"rgba({r}, {g}, {b}, {alpha:g})"


# --------------------------------------------------------------------------
# Emitters
# --------------------------------------------------------------------------

HEADER = """/* Generated by installer/tools/generate-theme.py. Do not edit by hand.
 *
 * A Material 3 tonal system whose key colours are measured from the KibaOS
 * mark. Tones are solved in OKLCh against a CIELAB lightness target, which
 * approximates Material 3's HCT rather than reproducing it; the role mapping,
 * shape scale, state layers and type scale follow the published spec.
 *
 * libadwaita's own named colours are redefined from the same roles, so every
 * stock widget wears this palette instead of being fought with overrides.
 */
"""


#: What the high contrast sheets add on top of the shared component rules.
#:
#: The tone table alone is not enough, and the measurement says why: a card
#: against its ground is 1.05:1 in the normal schemes. It is not separated by
#: tone at all, it is separated by a one pixel outline, and pushing a 1.05:1
#: relationship further apart leaves it at 1.05:1. So the surfaces that had no
#: outline get one, and the ones that had a hairline get a line somebody can
#: actually see.
#:
#: This is also why high contrast is not a filter over the existing scheme. A
#: filter can change colours. It cannot add an edge that was never drawn.
HIGH_CONTRAST_RULES = """
/* ---- high contrast: every container gets an edge --------------------- */

.kibaos-pane,
.kibaos-pane-flat,
.kibaos-hero,
.card,
.kibaos-live-step,
.kibaos-waiting,
row.activatable,
list.boxed-list {
  border: 2px solid @m3_outline;
}

/* The gate keeps its own edge and gets it thicker, because it is the one
   surface that must not look like the others. */
.kibaos-danger-pane {
  border: 3px solid @m3_error;
}

/* A focus ring somebody can actually see, which is the clearest case of a
   change that helps everybody and is noticed by nobody. */
*:focus-visible {
  outline: 3px solid @m3_primary;
  outline-offset: 2px;
}

/* A container is not a control, and a ring around one is a debugging tool.

   `*:focus-visible` above is right for anything somebody can press, type in
   or choose, and wrong for the boxes those things sit in. The disk page put
   the initial focus on the list rather than on a row in it, so arriving at
   the page drew a purple rectangle around every disk on the machine at once.
   It looked like a debug overlay, which is the most alarming thing an
   installer can look like on the screen where you choose what to erase.

   The focus placement was fixed as well, and this is the part that stops it
   coming back from somewhere else. A container that takes focus still takes
   it; it just does not announce the fact by outlining the page.

   `list` is GTK's node name for a list box, `clamp`, `preferencesgroup`
   and `toolbarview` are libadwaita's. GTK marks every ancestor of the focused
   widget focus-visible, so a group left off this list drew a second ring
   around the erase gate's confirmation field. Anything not named here keeps
   the ring. */
window:focus-visible,
box:focus-visible,
grid:focus-visible,
stack:focus-visible,
overlay:focus-visible,
paned:focus-visible,
viewport:focus-visible,
scrolledwindow:focus-visible,
list:focus-visible,
flowbox:focus-visible,
clamp:focus-visible,
preferencesgroup:focus-visible,
toolbarview:focus-visible,
banner:focus-visible {
  outline: none;
}

/* A row's ring goes inside it. Offset outward, a focused row in a boxed list
   drew its ring over the separator and over the row above, which reads as two
   rows being wrong rather than as one row being chosen. */
row:focus-visible {
  outline-offset: -2px;
}

/* The icon tile stops being a coloured disc, because a coloured disc at high
   contrast is a grey disc. */
.kibaos-icon-tile {
  border: 2px solid @m3_outline;
}
"""


def emit_css(scheme: dict[str, str], name: str) -> str:
    """One complete stylesheet for one scheme.

    Two files rather than one, because GTK's `@define-color` is global: there
    is no selector, no media query and no cascade that can give a named colour
    a second value for the dark scheme. A single sheet therefore pins every
    custom surface to whichever scheme it was generated from - which is what
    this file used to do, and why the dark scheme drew light-coloured cards on
    a dark window with text nobody could read.

    So the widget layer loads whichever of these matches, and swaps the
    provider when the scheme changes. The component rules are identical in
    both; only the role table underneath them differs.
    """
    out = [HEADER, f"\n/* ---- Material 3 roles, {name} ---- */"]
    for role, value in scheme.items():
        out.append(f"@define-color m3_{role} {value};")
    out.append("\n/* ---- libadwaita, mapped onto the roles ---- */")
    out.append(_adw_map(scheme))
    out.append("\n/* ---- state layers ---- */")
    out.append(f"@define-color m3_hover {rgba(scheme['on_surface'], STATE['hover'])};")
    out.append(f"@define-color m3_focus {rgba(scheme['primary'], STATE['focus'])};")
    out.append(f"@define-color m3_pressed {rgba(scheme['on_surface'], STATE['pressed'])};")
    out.append("\n" + _components())
    # rstrip then one newline: the component block already ends with one, and a
    # file that ends in a blank line trips `git diff --check` on every commit.
    if "high contrast" in name:
        out.append(HIGH_CONTRAST_RULES)
    return "\n".join(out).rstrip() + "\n"


def _adw_map(s: dict[str, str]) -> str:
    pairs = [
        ("window_bg_color", "surface"),
        ("window_fg_color", "on_surface"),
        ("view_bg_color", "surface_container_lowest"),
        ("view_fg_color", "on_surface"),
        ("headerbar_bg_color", "surface_container"),
        ("headerbar_fg_color", "on_surface"),
        ("headerbar_border_color", "outline_variant"),
        ("headerbar_backdrop_color", "surface"),
        ("headerbar_shade_color", "outline_variant"),
        ("card_bg_color", "surface_container_low"),
        ("card_fg_color", "on_surface"),
        ("dialog_bg_color", "surface_container_high"),
        ("dialog_fg_color", "on_surface"),
        ("popover_bg_color", "surface_container_high"),
        ("popover_fg_color", "on_surface"),
        ("sidebar_bg_color", "surface_container_low"),
        ("sidebar_fg_color", "on_surface"),
        ("accent_bg_color", "primary"),
        ("accent_fg_color", "on_primary"),
        ("accent_color", "primary"),
        ("destructive_bg_color", "error"),
        ("destructive_fg_color", "on_error"),
        ("destructive_color", "error"),
        ("error_bg_color", "error"),
        ("error_fg_color", "on_error"),
        ("error_color", "error"),
        ("success_bg_color", "tertiary"),
        ("success_fg_color", "on_tertiary"),
        ("success_color", "tertiary"),
        ("warning_bg_color", "warning_container"),
        ("warning_fg_color", "on_warning_container"),
        ("warning_color", "warning"),
    ]
    return "\n".join(f"@define-color {name} {s[role]};" for name, role in pairs)


def _components() -> str:
    return _type_scale() + COMPONENT_CSS


def pt(px: float) -> str:
    """A size in points, from the Material 3 table's pixels.

    Points, not pixels, and this is the whole reason the text scale control
    does anything at all. A GTK CSS pixel is absolute: `gtk-xft-dpi` moves
    `pt` and leaves `px` exactly where it was. Every size here was in `px`,
    and every string in this installer carries one of these classes, so
    setting the accessibility control to 200% moved nothing on the screen. It
    was measured: a plain label went 280px to 559px to 838px across 100, 200
    and 300 percent, and `m3-body-medium` sat at 314px at all three.

    72 points to the inch against the 96 dpi the table was drawn at, so the
    numbers are three quarters of the pixel figures and the design at 100% is
    unchanged to the pixel.
    """
    value = px * 0.75
    text = f"{value:.4f}".rstrip("0").rstrip(".")
    return text or "0"


def _type_scale() -> str:
    """Every role in the Material 3 type scale, emitted from the spec table.

    Written out rather than hand-picked, because a class the widget layer asks
    for and the stylesheet does not carry is not an error anywhere: the label
    simply renders at the default size and the hierarchy quietly collapses.
    """
    lines = ['/* ---- type scale ---- */', '',
             '/* Sizes in points rather than pixels, so that the text scale',
             '   control reaches them. See `pt` above: a CSS pixel is absolute',
             '   in GTK and does not move with `gtk-xft-dpi`. */',
             'window.kibaos {',
             '  font-family: "Adwaita Sans", "Cantarell", sans-serif;',
             f'  font-size: {pt(15)}pt;',
             '  line-height: 1.5;',
             '}',
             '']
    for name, (size, weight, tracking, line) in TYPE.items():
        selector = ".m3-" + name.replace("_", "-")
        lines.append(
            f"{selector} {{ font-size: {pt(size)}pt; font-weight: {weight}; "
            f"letter-spacing: {pt(tracking)}pt; line-height: {line}; }}"
        )
    return "\n".join(lines)


COMPONENT_CSS = r"""

/* The machine voice. Everything the user has to match against hardware or
   type back exactly is set here, never in the prose face. */
.kibaos-mono {
  font-family: "JetBrains Mono", "Adwaita Mono", monospace;
  font-feature-settings: "zero" 1, "ss01" 1;
  letter-spacing: 0.2px;
}

/* A row whose value is machine text and whose label is prose: the disk path
   under "Disk" on the review page. Only the value takes the machine face. */
.kibaos-mono-value .subtitle {
  font-family: "JetBrains Mono", "Adwaita Mono", monospace;
  font-feature-settings: "zero" 1, "ss01" 1;
  letter-spacing: 0.2px;
}

/* ---- surfaces --------------------------------------------------------- */

/* The glass card. Material 3 Expressive calls for surfaces that sit in a
   tonal family rather than a grey one, corners that are not all the same, and
   an edge that catches the light instead of a shadow that drops one. So a card
   is a faint tint of the primary over the sheet, four different radii, and a
   hairline in the outline that is lighter than the fill. Opaque, and that is
   not a compromise: it is what keeps every measured contrast pair true. */

.kibaos-pane {
  background: @m3_surface_container_low;
  border-radius: 16px;
  border: 1px solid @m3_outline_variant;
}

.kibaos-pane-flat {
  background: @m3_surface_container_low;
  border-radius: 16px;
  border: 1px solid @m3_outline_variant;
}

/* The top bar, as one pill that floats over the wallpaper. Every control that
   belongs to the window rather than to a page lives in it, so the bar reads as
   a single piece of chrome instead of a row of loose icons. */
.kibaos-topbar {
  background: @m3_surface_container;
  border-radius: 999px;
  border: 1px solid @m3_outline_variant;
  padding: 6px 12px;
}

.kibaos-hero {
  background: @m3_surface;
}

/* ---- the photograph, and the sheet that stands on it -------------------

   `.kibaos-grounded` is set on the window, and only when a wallpaper is
   actually being drawn. Every rule that exists because of one is scoped under
   it. An image with no wallpapers staged, a window in high contrast and a
   window with the black ground on get the same sheet without the margins:
   the page is still one card, it just sits flush on the window.

   The sheet is opaque, and that is the whole safety argument rather than a
   detail of it. Every foreground and background pair the theme test measures
   is still the pair that is on the screen, because there is no text anywhere
   in this installer that sits on a photograph: the pages are on this, and the
   chrome above and below them is on a band the backdrop paints at full
   opacity behind exactly the height the chrome turned out to be.

   Margins here rather than on the box inside it, because the page's own
   forty four pixels of breathing room belong inside the ground, and the gap
   between the ground and the hairline above it does not.

   Four different radii, like the reference panel: 42 top left, 30 top right,
   44 bottom right, 34 bottom left. Material 3 Expressive breaks the square
   corner on purpose, and an installer with one rounded rectangle on every
   surface is the flattest possible version of that idea. */

.kibaos-sheet {
  /* One flat surface, one radius, one hairline. The corporate reading is
     deliberate: nothing on this page is glass, and a card that sits on a
     single tone is the surface the rest of the design can be quiet against.

     Present in every scheme, not only over a photograph. Black and high
     contrast both turn the wallpaper off, so a sheet that only existed under
     a picture left the page with no container at all and its cards floating
     on the backdrop in one flat tone. */
  background: @m3_surface;
  border-radius: 20px;
  border: 1px solid @m3_outline_variant;
}

/* A floating sheet needs room above and below it, and a sheet that stands on
   the window does not. Only the margin is conditional now. */
.kibaos-grounded .kibaos-sheet {
  margin-top: 16px;
  margin-bottom: 8px;
}

/* The credit line under the action bar: where the photograph is, and a way to
   ask for a different one. The smallest control in the product, and the only
   one whose job is to answer a question nobody has to ask. */
.kibaos-caption {
  padding: 1px 8px;
  min-height: 0;
  min-width: 0;
}

/* ---- the card behind the caption ---------------------------------------
   Where the picture is, what is in it, and one true thing about the place.
   A surface rather than a tooltip, because it holds a photograph and four
   lines of text and a tooltip holds neither of those well. The radius is the
   dialog radius rather than the tooltip radius for the same reason: it is a
   small piece of the interface, not a label that grew. */
.kibaos-wallpaper-card > contents {
  padding: 16px;
  border-radius: 18px;
}

.kibaos-wallpaper-thumb {
  border-radius: 12px;
}

/* ---- the erase gate: serious, and legible ------------------------------
   This was `background: @m3_error_container` on a pane whose own padding is
   16px, with a boxed list inside it painting its own surface on top. The fill
   therefore only ever showed as a 16px ring of #93000c, which reads as a
   certificate error rather than as a warning, and it framed the four facts
   somebody is meant to be checking against the sticker on their drive. Alarm
   around the thing you need to read carefully is the wrong way round.

   Still the one surface in the installer with an error edge and an error
   ground, so it is still nothing else on any other page. It just no longer
   shouts over its own contents. The list inside goes transparent so the
   ground is one surface rather than a border. */

.kibaos-danger-pane {
  background: @m3_danger_surface;
  color: @m3_on_danger_surface;
  border-radius: 16px;
  border: 1px solid @m3_error;
}

.kibaos-danger-pane list,
.kibaos-danger-pane listview,
.kibaos-danger-pane row {
  background: transparent;
  color: inherit;
}

/* Scoped to the editable text. Applied to the whole row, the 17px and the
   letter spacing landed on the floating title too, which is how "Type the
   confirmation" came out as "Type the confirmatio..." above the field. */
.kibaos-token-field text {
  font-family: "JetBrains Mono", "Adwaita Mono", monospace;
  font-size: 12.75pt;
  letter-spacing: 0.9pt;
}

/* ---- stage list ------------------------------------------------------- */

.kibaos-stage-done { color: @m3_tertiary; }
.kibaos-stage-active { color: @m3_primary; font-weight: 600; }
.kibaos-stage-failed { color: @m3_error; }
.kibaos-stage-waiting { color: @m3_outline; }

/* ---- signal strength and other data readouts -------------------------- */

.kibaos-metric {
  font-family: "JetBrains Mono", "Adwaita Mono", monospace;
  font-size: 9pt;
  color: @m3_on_surface_variant;
}

/* The clock, the battery and the network, top right. One step back from the
   interface, because they are true all the time and are therefore never the
   thing being answered. The battery gains the warning colour, and only the
   battery, and only when it is low and unplugged: everything else in here is
   a fact rather than a problem. */
.kibaos-status {
  color: @m3_on_surface_variant;
}

.kibaos-status.warning,
.kibaos-status .warning {
  color: @m3_warning;
}

/* What the keys on the waiting card's board do. Below the score and quieter
   than it, because it is read once per game and the score is read constantly.
   Thirteen games with thirteen control schemes and no line saying which is
   this one is the easiest way to build an arcade nobody plays. */
.kibaos-wait-hint {
  color: @m3_outline;
  font-size: 8pt;
}

/* ---- state layers ----------------------------------------------------- */
/* Material 3 expresses interaction as an opacity layer over the container,
   not as a different colour. Same here, so hover on a primary surface and
   hover on a neutral one stay recognisably the same gesture. */

.kibaos-selectable:hover { background-image: image(alpha(@m3_on_surface, 0.08)); }
.kibaos-selectable:active { background-image: image(alpha(@m3_on_surface, 0.10)); }
.kibaos-selectable:focus-visible {
  outline: 2px solid @m3_primary;
  outline-offset: -2px;
}

/* ---- focus, on everything --------------------------------------------- */
/*
   This used to be on the disk and network rows only, which are the two places
   somebody is obviously choosing between things. Everything else fell back to
   whatever GTK draws by default, and on a dark surface a default focus ring is
   easy to lose track of.

   It is the clearest case of the rule this whole pass keeps arriving at: a
   change that costs nothing, is invisible to anybody using a pointer, and is
   the difference between usable and not for anybody who is not.

   `:focus-visible` rather than `:focus`, so it appears for the keyboard and
   stays out of the way of the mouse.
*/
*:focus-visible {
  outline: 2px solid @m3_primary;
  outline-offset: 2px;
}

/* A container is not a control, and a ring around one is a debugging tool.

   `*:focus-visible` above is right for anything somebody can press, type in
   or choose, and wrong for the boxes those things sit in. The disk page put
   the initial focus on the list rather than on a row in it, so arriving at
   the page drew a purple rectangle around every disk on the machine at once.
   It looked like a debug overlay, which is the most alarming thing an
   installer can look like on the screen where you choose what to erase.

   The focus placement was fixed as well, and this is the part that stops it
   coming back from somewhere else. A container that takes focus still takes
   it; it just does not announce the fact by outlining the page.

   `list` is GTK's node name for a list box, `clamp`, `preferencesgroup`
   and `toolbarview` are libadwaita's. GTK marks every ancestor of the focused
   widget focus-visible, so a group left off this list drew a second ring
   around the erase gate's confirmation field. Anything not named here keeps
   the ring. */
window:focus-visible,
box:focus-visible,
grid:focus-visible,
stack:focus-visible,
overlay:focus-visible,
paned:focus-visible,
viewport:focus-visible,
scrolledwindow:focus-visible,
list:focus-visible,
flowbox:focus-visible,
clamp:focus-visible,
preferencesgroup:focus-visible,
toolbarview:focus-visible,
banner:focus-visible {
  outline: none;
}

/* A row's ring goes inside it. Offset outward, a focused row in a boxed list
   drew its ring over the separator and over the row above, which reads as two
   rows being wrong rather than as one row being chosen. */
row:focus-visible {
  outline-offset: -2px;
}

/* A text field row already draws its own focus edge in the primary colour.
   The two rings above landed on it as well, one on the row and one on the
   text inside it, so the erase gate's confirmation field wore three nested
   rectangles while somebody typed the one thing on that page that matters. */
row.entry:focus-visible,
row.entry text:focus-visible {
  outline: none;
}

/* ---- motion ----------------------------------------------------------- */
/* Material 3 emphasised easing. Applied only where a change of state needs
   acknowledging; nothing here loops. */

.kibaos-transition {
  transition: background 220ms cubic-bezier(0.2, 0, 0, 1),
              color 220ms cubic-bezier(0.2, 0, 0, 1),
              opacity 220ms cubic-bezier(0.2, 0, 0, 1);
}

/* ---- readiness -------------------------------------------------------- */
/* The verdict is the loudest surface in the product, and it is the only one
   whose colour is the message rather than decoration: a tonal container in
   the tertiary, secondary or error family, read before any of the findings
   under it. Material 3 calls these container roles, and the reason to use
   them here rather than a plain accent is that each one arrives with an
   `on_` colour that is guaranteed against it. */

.kibaos-verdict {
  border-radius: 16px;
  padding: 20px 24px;
}

.kibaos-verdict-ok {
  background: @m3_tertiary_container;
  color: @m3_on_tertiary_container;
}

.kibaos-verdict-attention {
  background: @m3_secondary_container;
  color: @m3_on_secondary_container;
}

.kibaos-verdict-blocked {
  background: @m3_error_container;
  color: @m3_on_error_container;
}

/* The one step that is happening, and the card it happens in.

   Roomier than the other cards on purpose. It holds four things - the step,
   the ribbon, the count under it and the pacing - and it is the only thing on
   this page that anybody is looking at, so it gets the padding of something
   that matters rather than the padding of a list row. */
.card {
  border-radius: 16px;
}

.kibaos-live-step {
  border-radius: 16px;
  padding: 22px;
  background: @m3_surface_container_low;
  border: 1px solid @m3_outline_variant;
}

/* And the card underneath, which is deliberately quieter: it holds the thing
   to read or the thing to play, and it must not compete with the install. */
.kibaos-waiting {
  padding: 18px;
  background: @m3_surface_container;
  border-radius: 16px;
}

/* The verdict's own glyph, in a disc of its container's ink. Material 3 puts
   a leading icon in a shape rather than loose beside the text, and at this
   size - the first thing on the first page - the difference is between a
   decoration and a verdict. */
.kibaos-verdict-badge {
  border-radius: 999px;
  padding: 13px;
}

.kibaos-verdict-ok .kibaos-verdict-badge {
  background: alpha(@m3_on_tertiary_container, 0.12);
}

.kibaos-verdict-attention .kibaos-verdict-badge {
  background: alpha(@m3_on_secondary_container, 0.12);
}

.kibaos-verdict-blocked .kibaos-verdict-badge {
  background: alpha(@m3_on_error_container, 0.12);
}

/* One finding's subject, in the same shape one size down. Five identical
   ticks in a column tell you five things passed and nothing about what they
   were; the tile is what makes the page scannable without reading it. The
   state is carried by the tile's colour and by the mark at the other end of
   the row, so a finding that needs attention is visible from across a desk. */
.kibaos-icon-tile {
  border-radius: 999px;
  padding: 9px;
  background: @m3_surface_container_high;
  color: @m3_on_surface_variant;
}

.kibaos-tile-ok {
  background: @m3_tertiary_container;
  color: @m3_on_tertiary_container;
}

.kibaos-tile-warn {
  background: @m3_secondary_container;
  color: @m3_on_secondary_container;
}

.kibaos-tile-blocked {
  background: @m3_error_container;
  color: @m3_on_error_container;
}

/* What to do about it. Only ever present on a card that needs an answer. */
.kibaos-action { color: @m3_on_surface; }

.kibaos-glyph-ok { color: @m3_tertiary; }
.kibaos-glyph-warn { color: @m3_secondary; }
.kibaos-glyph-blocked { color: @m3_error; }

/* ---- disclosure ------------------------------------------------------- */
/* Advanced storage and the technical details both live behind one of these.
   Neither is hidden because it is dangerous; they are folded because the
   default answer is right for almost everyone and an expanded page of
   choices reads as a page of decisions you are required to make. */

.kibaos-disclosure {
  background: @m3_surface_container_low;
  border-radius: 12px;
  padding: 8px 14px;
  border: 1px solid @m3_outline_variant;
}

/* GTK builds an expander as box > title > (arrow + label), so the header row
   is reached through `title` rather than by styling the widget itself. */
.kibaos-disclosure > box > title {
  color: @m3_primary;
  font-weight: 600;
  padding: 4px 0;
}

.kibaos-disclosure > box > title:hover {
  background-image: image(alpha(@m3_primary, 0.08));
  border-radius: 8px;
}

/* ---- scheme toggle ---------------------------------------------------- */

/* ---- controls ----------------------------------------------------------
   Material 3 Expressive is a pill and a disc: every control is fully rounded,
   and a control that is a single icon is a filled circle rather than a
   square with a symbol in it. The reference panel is nothing but those two
   shapes, a tonal family behind them and one bright accent. */

button {
  border-radius: 999px;
}

button.suggested-action {
  border-radius: 999px;
  padding: 11px 28px;
  min-height: 44px;
  font-weight: 600;
}

button.destructive-action {
  border-radius: 999px;
  font-weight: 700;
}

entry {
  border-radius: 18px;
}

switch {
  border-radius: 999px;
}

progressbar trough {
  border-radius: 999px;
  min-height: 8px;
  background: @m3_surface_container_highest;
}

progressbar progress {
  border-radius: 999px;
  background: @m3_primary;
}

list.boxed-list {
  border-radius: 16px;
}

list.boxed-list > row {
  border-radius: 12px;
}

/* Rows sit a step above the sheet, not a step below it. On a dark scheme the
   stock row fill is darker than the page, which reads as holes cut in the
   glass rather than as tiles resting on it. */
.kibaos-grounded .kibaos-sheet list.boxed-list > row,
.kibaos-grounded .kibaos-sheet row.activatable {
  background: @m3_surface_container_low;
}

popover > contents,
dialog {
  border-radius: 20px;
}

.kibaos-scheme-button,
.kibaos-chrome-button {
  border-radius: 999px;
  padding: 4px;
  min-width: 34px;
  min-height: 34px;
  background: transparent;
}

.kibaos-scheme-button:checked {
  background: @m3_secondary_container;
  color: @m3_on_secondary_container;
}

/* ---- ChromeOS Flex presentation ---------------------------------------

   The same widgets, wearing the language of the ChromeOS Flex installer.

   That installer is a pale full-bleed page with no card under the prose, a
   heading in regular weight at the top left, white outlined rows for
   anything that is a choice, and one filled pill in the corner that
   commits the step. Nothing floats, nothing is glass, and the only strong
   colour on a page is the button that moves it forward.

   The palette is still this product's: the primary is the mark's blue, not
   Google Blue. The point is the shape of the screen, not another company's
   colour, and the desktop's own palette is the same one for the same reason.

   These rules come last on purpose. They override the Material component
   block above through the cascade rather than by editing it in place, so
   there is one place to read what the Flex layer changes and one place to
   put it back. */

window.kibaos {
  background: @m3_surface;
}

/* The welcome screen is plain white, the ground the mascot artwork was made
   for, so the artwork blends into the page instead of sitting in a box. The
   ink is fixed to the light scheme so the page reads the same in every
   scheme. */
window.kibaos.kibaos-white {
  background: #ffffff;
  color: #191c20;
}

.kibaos-white .dim-label {
  color: #414753;
}

/* Regular-weight headings. The Material scale is set in 700, which reads as
   a poster at installer sizes; Flex sets its headings in the same face at
   the same size and one weight down, and that is most of the difference. */
.m3-display-large,
.m3-display-medium,
.m3-display-small,
.m3-headline-large,
.m3-headline-medium,
.m3-headline-small {
  font-weight: 400;
  letter-spacing: 0;
}

.m3-display-small { font-size: 24pt; }
.m3-headline-large { font-size: 22.5pt; }
.m3-headline-small { font-size: 19.5pt; }
.m3-body-large { font-size: 12pt; }

.dim-label { color: @m3_on_surface_variant; }

/* No sheet. The page is the page, edge to edge, on the window's own pale
   ground, which is what the Flex installer looks like on the media. */
.kibaos-sheet,
.kibaos-grounded .kibaos-sheet {
  background: transparent;
  border: none;
  border-radius: 0;
  margin-top: 0;
  margin-bottom: 0;
}

/* A chrome bar of loose controls, not a floating pill. */
.kibaos-topbar {
  background: transparent;
  border: none;
  padding: 0;
}

/* White, outlined, sixteen-pixel corners: the Flex choice row. */
.kibaos-pane,
.kibaos-pane-flat,
.kibaos-live-step,
.kibaos-waiting,
.kibaos-disclosure {
  background: @m3_surface_container_lowest;
  border: 1px solid @m3_outline_variant;
  border-radius: 16px;
}

.kibaos-sheet list.boxed-list > row,
.kibaos-sheet row.activatable,
.kibaos-grounded .kibaos-sheet list.boxed-list > row,
.kibaos-grounded .kibaos-sheet row.activatable {
  background: @m3_surface_container_lowest;
}

/* The erase gate as the modal it is in the reference: a white card with a
   rounded corner and an outline, floating over the page it belongs to. */
.kibaos-dialog {
  background: @m3_surface_container_lowest;
  border: 1px solid @m3_outline_variant;
  border-radius: 28px;
  padding: 32px;
}

/* And the failure panel as the reference draws it: the whole column in a
   card outlined in the error colour, so the state is readable from across
   the room rather than from the heading alone. */
.kibaos-error-card {
  background: @m3_surface_container_lowest;
  border: 1px solid @m3_error;
  border-radius: 16px;
  padding: 24px;
}

.kibaos-welcome-art {
  border-radius: 16px;
}

/* One filled pill that commits, and outlined pills for everything else. */
button.suggested-action {
  background: @m3_primary;
  color: @m3_on_primary;
  border-radius: 999px;
  padding: 8px 24px;
  min-height: 36px;
  font-weight: 500;
}

button.pill {
  border-radius: 999px;
  padding: 8px 24px;
  min-height: 36px;
  font-weight: 500;
}

button.pill:not(.suggested-action):not(.destructive-action) {
  background: transparent;
  border: 1px solid @m3_outline;
}

entry { border-radius: 8px; }

/* The way back, as the reference draws it: a chevron and a word, with no
   container at all. It is a direction, not a choice, and a pill around it
   would give it the same weight as the button that commits the page. */
.kibaos-back {
  background: transparent;
  border: none;
  border-radius: 999px;
  padding: 4px 10px;
  min-height: 0;
  color: @m3_on_surface_variant;
  font-weight: 500;
}

.kibaos-back:hover {
  background-image: image(alpha(@m3_on_surface, 0.08));
}
"""


#: What ChromeOS calls each ramp, and which of ours it is.
#:
#: `ui/chromeos/styles/cros_ref_colors.json5` is the tonal palette the whole
#: desktop resolves through: `cros_sys_colors.json5` maps every semantic role
#: onto these, and Ash reads the semantic roles. Regenerating this one file
#: from the brand moves the shelf, the launcher, Settings and every dialog at
#: once, which is the difference between theming a desktop and patching a
#: hundred call sites.
#:
#: Chromium ships it as Google's palette, so `primary40` is Google Blue. An
#: installer that derives its entire appearance from the mark, handing over to
#: a desktop painted in another company's blue, is the largest visible seam in
#: this product.
CROS_REF_RAMPS = {
    "primary": "primary",
    "secondary": "secondary",
    "tertiary": "tertiary",
    "neutral": "neutral",
    "neutralvariant": "neutral_variant",
    "error": "error",
    # ChromeOS keeps four fixed accent ramps for states. Ours are the same
    # colours the installer already uses for the same meanings, so a warning
    # on the desktop and a warning in the installer are one colour.
    "red": "error",
    "yellow": "warning",
    "green": "success",
    # The brand's aqua is the blue this product has. Leaving Google Blue here
    # would put it back on every surface that asks for a blue.
    "blue": "tertiary",
    # Upstream writes these three with quoted keys because of the hyphen.
    "sparkle-analog": "sparkle_analog",
    "sparkle-complement": "sparkle_complement",
    "sparkle-muted": "sparkle_muted",
}

#: The stops ChromeOS reads, per ramp, mirroring what upstream defines.
#:
#: Not one list. Most ramps carry thirteen stops, `neutral` carries sixteen
#: and `secondary` fifteen, because `cros_sys_colors.json5` reaches for tones
#: in those two that nothing else uses. Emitting a single set looks correct
#: and fails the build with "Cannot find color cros.ref.secondary12", which is
#: at least a good error.
CROS_REF_STANDARD = [0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 95, 99, 100]
CROS_REF_TONES = {
    "neutral": [0, 8, 10, 15, 20, 25, 30, 40, 50, 60, 70, 80, 90, 95, 99, 100],
    "secondary": [0, 10, 12, 15, 20, 30, 40, 50, 60, 70, 80, 90, 95, 99, 100],
}


def cros_ref_stops(ramp: str) -> list[int]:
    return CROS_REF_TONES.get(ramp, CROS_REF_STANDARD)


def emit_cros_ref(palettes: dict[str, dict[int, str]]) -> str:
    """`cros_ref_colors.json5`, from the same ramps the installer uses.

    Written as the file Chromium expects rather than as a patch over it, so
    the patch series carries one generated file and the check mode can prove
    it is still what the generator would produce.
    """
    missing = [our for our in CROS_REF_RAMPS.values() if our not in palettes]
    if missing:
        raise SystemExit(f"generate-theme: no ramp named {missing}")
    for theirs in CROS_REF_RAMPS:
        for stop in cros_ref_stops(theirs):
            if stop not in TONES:
                raise SystemExit(
                    f"generate-theme: ChromeOS reads {theirs} tone {stop} and "
                    f"this generator does not produce it")

    lines = [
        "/* Copyright 2022 The Chromium Authors",
        " * Use of this source code is governed by a BSD_style license that can be",
        " * found in the LICENSE file. */",
        "",
        "/*",
        " * cros.ref Color Tokens",
        " *",
        " * Generated by installer/tools/generate-theme.py. Do not edit by hand.",
        " *",
        " * The ramps are KibaOS's, measured from the mark in OKLab and solved",
        " * for perceptual lightness, which is where the installer's palette",
        " * comes from as well. Every semantic role in cros_sys_colors.json5",
        " * resolves through this file, so the desktop and the installer are one",
        " * palette by construction rather than by somebody keeping two lists of",
        " * hex codes in step.",
        " */",
        "{",
        "  token_namespace: 'cros.ref',",
        "  options: {",
        "    ColorMappings: {",
        "      set_name: 'CrosRef',",
        "    },",
        "    proto: {",
        "      field_name: 'palette_colors',",
        "      field_id: 1,",
        "    },",
        "  },",
        "  colors: {",
    ]
    for theirs, ours in CROS_REF_RAMPS.items():
        # A hyphen is not a bare JSON5 key, so those three are quoted, exactly
        # as upstream writes them.
        quote = "'" if "-" in theirs else ""
        for stop in cros_ref_stops(theirs):
            lines.append(
                f"    {quote}{theirs}{stop}{quote}: '{palettes[ours][stop]}',")
        lines.append("")
    lines[-1] = "  },"
    lines.append("}")
    return "\n".join(lines) + "\n"


#: The desktop's typeface, and why it is not the one Chromium asks for.
#:
#: `cros_gm3_typography.json5` asks for Google Sans, then Roboto, then generic
#: sans. KibaOS cannot ship Google Sans and does not want to, so the chain
#: lands on Roboto, which `chromiumos-ash` carries as a dependency purely to
#: satisfy it. The result is a desktop set in Google's typeface reached through
#: a fallback, while the installer next to it is set in Adwaita Sans with a
#: scale that was deliberately reworked. Two typefaces in one product, neither
#: of them chosen for the desktop.
#:
#: Adwaita Sans is a variable font and is already on every KibaOS machine,
#: because gtk4 depends on adwaita-fonts. ChromeOS separates a display family
#: from a text family; Adwaita has one, so both point at it and the weight in
#: each typeface does the work the second family was doing.
CROS_SANS = "'Adwaita Sans', 'Cantarell', sans-serif"
CROS_MONO = "'JetBrains Mono', 'Adwaita Mono', monospace"

#: ChromeOS's scale, with one of the three departures applied.
#:
#: The three ways this product's type scale departs from Material 3 are
#: written down where TYPE is defined. They do not all reach Ash, and the
#: reasons differ, so each is accounted for here.
#:
#: Headings carry weight: APPLIED. TYPE sets 600 from 36px down through 18px
#: and leaves the two largest sizes at 500, because at 52px and 44px there is
#: already enough presence and weight only makes it heavy. The same rule is
#: applied below to the `medium` family at 36, 32, 28, 24, 22 and 18, which is
#: every ChromeOS display size inside that band. Adwaita Sans carries a real
#: SemiBold instance, so this is a face the font has and not a synthesised one.
#: The `-regular` variants are deliberately untouched: upstream provides them
#: so a surface can opt out of medium, and a surface that wanted lighter still
#: has somewhere to go.
#:
#: Tracking is zero or negative: NOT EXPRESSIBLE HERE. A ChromeOS typeface has
#: exactly four properties, `font_family`, `font_size`, `font_weight` and
#: `line_height`, and `tools/style_variable_generator` has no concept of
#: letter spacing at all. Tracking cannot be carried by this file no matter
#: what is written in it. Reaching it means changing how Ash builds its font
#: lists, which is a different patch against different code, and it is not
#: done by editing tokens.
#:
#: Body text a size larger, with real leading: HELD. This is the one that
#: moves layout in both directions. Ash lays out with fixed pixel assumptions
#: in places, and a body size nobody has looked at is how a label ends up
#: clipped on one surface and nowhere else. Weight widens a glyph slightly and
#: cannot change a line box; size and line height change both. It waits for
#: eyes on a running desktop.
CROS_TYPEFACES = [
    ("display_0", "medium", 52, 500, 60),
    ("display_0-regular", "regular", 52, 400, 60),
    ("display_1", "medium", 44, 500, 52),
    ("display_2", "medium", 36, 600, 44),
    ("display_3", "medium", 32, 600, 40),
    ("display_3-regular", "regular", 32, 400, 40),
    ("display_4", "medium", 28, 600, 36),
    ("display_5", "medium", 24, 600, 32),
    ("display_6", "medium", 22, 600, 28),
    ("display_6-regular", "regular", 22, 400, 28),
    ("display_7", "medium", 18, 600, 24),
    ("title_1", "text_medium", 16, 500, 24),
    ("title_2", "text_bold", 13, 700, 20),
    ("headline_1", "text_medium", 15, 500, 22),
    ("button_1", "text_medium", 14, 500, 20),
    ("button_2", "text_medium", 13, 500, 20),
    ("body_0", "text_regular", 16, 400, 24),
    ("body_1", "text_regular", 14, 400, 20),
    ("body_2", "text_regular", 13, 400, 20),
    ("annotation_1", "text_regular", 12, 400, 18),
    ("annotation_2", "text_regular", 11, 400, 16),
    ("label_1", "text_medium", 10, 500, 10),
    ("label_2", "text_regular", 10, 400, 10),
]

CROS_FAMILIES = ["regular", "medium", "bold",
                 "text_regular", "text_medium", "text_bold"]


def emit_cros_typography() -> str:
    """`cros_gm3_typography.json5`, set in the face this product ships."""
    lines = [
        "/* Copyright 2023 The Chromium Authors",
        " * Use of this source code is governed by a BSD_style license that can be",
        " * found in the LICENSE file. */",
        "",
        "/*",
        " * Chrome OS typography styles for GM3.",
        " *",
        " * Generated by installer/tools/generate-theme.py. Do not edit by hand.",
        " *",
        " * The families are KibaOS's, which is the same face the installer is set",
        " * in. Upstream asks for Google Sans and falls through to Roboto, so a",
        " * machine walked through this product's installer signed into a desktop",
        " * set in a different typeface.",
        " *",
        " * The sizes and line heights are still ChromeOS's. The weights are not:",
        " * headings from 36px down through 18px are set at 600, which is the",
        " * difference between a heading and a big sentence. See CROS_TYPEFACES.",
        " */",
        "{",
        '  "options": {',
        '    "CSS": {',
        '      "prefix": "cros"',
        "    }",
        "  },",
        '  "typography": {',
        '    "font_families": {',
    ]
    for name in CROS_FAMILIES:
        lines.append(f'      font_family_kibaos_{name}: "{CROS_SANS}",')
    lines.append(f'      font_family_kibaos_mono: "{CROS_MONO}",')
    lines += [
        "    },",
        # No font_faces block. Upstream declares six @font-face rules pointing
        # at local Google Sans installations. Adwaita Sans is an ordinary
        # installed family that fontconfig resolves by name, so declaring
        # faces for it would be describing a thing that is already there.
        '    "font_faces": {',
        "    },",
        '    "typefaces": {',
    ]
    for index, (name, family, size, weight, height) in enumerate(CROS_TYPEFACES):
        tail = "," if index < len(CROS_TYPEFACES) - 1 else ""
        lines += [
            f'      "{name}": {{',
            f"        \"font_family\": '$font_family_kibaos_{family}',",
            f'        "font_size": {size},',
            f'        "font_weight": {weight},',
            f'        "line_height": {height}',
            f"      }}{tail}",
        ]
    lines += ["    }", "  }", "}"]
    return "\n".join(lines) + "\n"


def emit_python(palettes, light, dark, brand) -> str:
    lines = [
        '"""Generated by installer/tools/generate-theme.py. Do not edit by hand.',
        "",
        "The same Material 3 roles the stylesheet defines, for the parts of the",
        "interface that are drawn rather than styled. Cairo cannot read GTK CSS,",
        "so the aurora, the signal arcs and the stage timeline read their colours",
        "from here and stay in step with everything else by construction.",
        '"""',
        "",
        "from __future__ import annotations",
        "",
        f"BRAND_HUES = {{{', '.join(f'{k!r}: {v[0]:.3f}' for k, v in brand.items())}}}",
        "",
        "PALETTES = {",
    ]
    for name, ramp_ in palettes.items():
        body = ", ".join(f"{t}: {v!r}" for t, v in ramp_.items())
        lines.append(f"    {name!r}: {{{body}}},")
    lines.append("}")
    lines.append("")
    for label, scheme in (("LIGHT", light), ("DARK", dark)):
        lines.append(f"{label} = {{")
        for k, v in scheme.items():
            lines.append(f"    {k!r}: {v!r},")
        lines.append("}")
        lines.append("")
    lines.append(f"SHAPE = {SHAPE!r}")
    lines.append(f"STATE = {STATE!r}")
    lines.append(f"TYPE = {TYPE!r}")
    lines.append("")
    lines.append("")
    lines.append("def scheme(dark: bool) -> dict[str, str]:")
    lines.append('    """The role table for the scheme currently in use."""')
    lines.append("    return DARK if dark else LIGHT")
    lines.append("")
    lines.append("")
    lines.append("def rgb(value: str) -> tuple[float, float, float]:")
    lines.append('    """A role colour as Cairo wants it."""')
    lines.append("    return tuple(int(value[i:i + 2], 16) / 255 for i in (1, 3, 5))")
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true",
                        help="exit non-zero if the tree differs from a fresh generation")
    args = parser.parse_args()

    brand = measure_brand()
    palettes = build_palettes()
    light, dark = roles(palettes, False), roles(palettes, True)
    light_hc = high_contrast(light, palettes, False)
    dark_hc = high_contrast(dark, palettes, True)
    dark_oled = oled(dark, palettes)

    failures = []
    for scheme_name, scheme in (("light", light), ("dark", dark),
                                ("dark oled", dark_oled)):
        for fg, bg, want in CONTRAST_PAIRS:
            got = contrast(scheme[fg], scheme[bg])
            if got < want:
                failures.append(
                    f"{scheme_name}: {fg} on {bg} is {got:.2f}:1, needs {want}:1"
                )
    # The high contrast schemes are held to 7:1 on every pair, not to each
    # pair's own floor. That is the whole point of them: a pair that only ever
    # had to clear 4.5:1 is exactly the pair somebody turned this on to read.
    for scheme_name, scheme in (("light high contrast", light_hc),
                                ("dark high contrast", dark_hc)):
        for fg, bg, _want in CONTRAST_PAIRS:
            got = contrast(scheme[fg], scheme[bg])
            if got < 7.0:
                failures.append(
                    f"{scheme_name}: {fg} on {bg} is {got:.2f}:1, needs 7.0:1"
                )
    if failures:
        for line in failures:
            print(f"generate-theme: {line}", file=sys.stderr)
        return 1

    lib = os.path.join(ROOT, "installer", "lib", "kibaos_gui")
    targets = {
        os.path.join(lib, "theme.css"): emit_css(light, "light"),
        os.path.join(lib, "theme-dark.css"): emit_css(dark, "dark"),
        os.path.join(lib, "theme-hc.css"): emit_css(light_hc, "light high contrast"),
        os.path.join(lib, "theme-dark-hc.css"): emit_css(dark_hc, "dark high contrast"),
        os.path.join(lib, "theme-oled.css"): emit_css(dark_oled, "dark oled"),
        os.path.join(lib, "tokens.py"): emit_python(palettes, light, dark, brand),
        # The desktop's own palette, from the same ramps. Kept in the tree
        # beside the patch that carries it into Chromium, so `--check` can
        # prove the two have not drifted.
        os.path.join(ROOT, "patches", "generated",
                     "cros_ref_colors.json5"): emit_cros_ref(palettes),
        os.path.join(ROOT, "patches", "generated",
                     "cros_gm3_typography.json5"): emit_cros_typography(),
    }
    os.makedirs(os.path.join(ROOT, "patches", "generated"), exist_ok=True)
    stale = []
    for path, content in targets.items():
        current = open(path).read() if os.path.exists(path) else None
        if current == content:
            continue
        if args.check:
            stale.append(os.path.relpath(path, ROOT))
        else:
            open(path, "w").write(content)
    if stale:
        print("generate-theme: out of date: " + ", ".join(stale), file=sys.stderr)
        return 1
    if not args.check:
        print(f"generate-theme: wrote {len(targets)} files")
        for name, (h, c) in brand.items():
            print(f"  {name:6} hue {h:6.1f}  chroma {c:.4f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
