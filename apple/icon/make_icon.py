#!/usr/bin/env python3
"""Generate the Haven app icon: a warm sunset gradient with a glowing constellation
of connected 'kin' nodes. Renders at 4x and downsamples for crisp anti-aliasing."""
import os
from PIL import Image, ImageDraw, ImageFilter

OUT = os.path.join(os.path.dirname(__file__), "..", "HavenApp", "Assets.xcassets",
                   "AppIcon.appiconset", "icon_1024.png")
SIZE = 1024
SS = 4
S = SIZE * SS

def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))

def gradient(size, stops):
    """True corner-to-corner diagonal multi-stop gradient (top-left → bottom-right),
    built small and scaled up so it's smooth and cheap."""
    n = 180
    small = Image.new("RGB", (n, n))
    px = small.load()
    seg = len(stops) - 1
    for y in range(n):
        for x in range(n):
            t = (x + y) / (2 * (n - 1))
            i = min(int(t * seg), seg - 1)
            lt = t * seg - i
            px[x, y] = lerp(stops[i], stops[i + 1], lt)
    return small.resize((size, size), Image.BILINEAR)

SUNSET = [(124, 58, 237), (236, 72, 153), (245, 158, 11)]

# Node layout (in 1024 space): a friendly cluster with a central "you" node. This is THE Haven
# mark; make_android_icons.py draws every Android icon from these same numbers.
NODES = [
    (512, 516, 78),   # center (you)
    (512, 286, 50),   # top
    (286, 470, 54),   # left
    (738, 470, 54),   # right
    (372, 736, 48),   # bottom-left
    (652, 736, 48),   # bottom-right
]
EDGES = [(0, 1), (0, 2), (0, 3), (0, 4), (0, 5),   # spokes
         (1, 2), (1, 3), (2, 4), (3, 5)]            # the pentagon's outline
LINE_ALPHA = 150
LINE_WIDTH = 11

def render(stops, bleed=0):
    """The icon as an RGB image with the given three gradient stops: 1024 square, or with
    `bleed` extra pixels on every side (gradient clamped, mark unmoved) for Android's
    adaptive icons, whose mask shows only the middle of the layer."""
    side = SIZE + 2 * bleed
    full = side * SS
    if bleed:
        n = 270
        small = Image.new("RGB", (n, n))
        px = small.load()
        seg = len(stops) - 1
        for y in range(n):
            for x in range(n):
                u = x / (n - 1) * side - bleed
                v = y / (n - 1) * side - bleed
                t = min(max((u + v) / (2 * SIZE), 0.0), 1.0)
                i = min(int(t * seg), seg - 1)
                px[x, y] = lerp(stops[i], stops[i + 1], t * seg - i)
        bg = small.resize((full, full), Image.BILINEAR)
    else:
        bg = gradient(S, stops)

    def scale(p):
        return tuple((v + bleed) * SS for v in p)

    # Lines layer (soft white links).
    lines = Image.new("RGBA", (full, full), (0, 0, 0, 0))
    ld = ImageDraw.Draw(lines)
    for a, b in EDGES:
        x1, y1, _ = NODES[a]
        x2, y2, _ = NODES[b]
        ld.line([scale((x1, y1)), scale((x2, y2))], fill=(255, 255, 255, LINE_ALPHA),
                width=LINE_WIDTH * SS)

    # Nodes layer (solid white discs).
    discs = Image.new("RGBA", (full, full), (0, 0, 0, 0))
    dd = ImageDraw.Draw(discs)
    for x, y, r in NODES:
        cx, cy = scale((x, y))
        rr = r * SS
        dd.ellipse([cx - rr, cy - rr, cx + rr, cy + rr], fill=(255, 255, 255, 255))

    # Glow = heavily blurred copy of the discs+lines.
    glow_src = Image.alpha_composite(lines, discs)
    glow = glow_src.filter(ImageFilter.GaussianBlur(radius=26 * SS))

    canvas = bg.convert("RGBA")
    canvas = Image.alpha_composite(canvas, glow)
    canvas = Image.alpha_composite(canvas, lines)
    canvas = Image.alpha_composite(canvas, discs)

    return canvas.convert("RGB").resize((side, side), Image.LANCZOS)

def main():
    out = render(SUNSET)
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    out.save(OUT, "PNG")
    print("wrote", os.path.normpath(OUT))

if __name__ == "__main__":
    main()
