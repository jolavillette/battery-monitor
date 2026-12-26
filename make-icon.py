#!/usr/bin/env python3
"""Draws battery.ico for battery-monitor.ps1 (window, taskbar and shortcut icon).

Each size is drawn on its own pixel grid rather than scaled down from the largest one, so 16 and 24 px stay sharp.
Dark outline and light inside: the shape reads on a light and on a dark taskbar. Needs Pillow (append_images, 8.1+).
Usage: python3 make-icon.py [output.ico]   (default: battery.ico next to this script)
"""
import os
import sys

from PIL import Image, ImageDraw

SIZES = [16, 20, 24, 32, 40, 48, 64, 256]
OUTLINE = (45, 45, 45, 255)
INSIDE = (245, 245, 245, 255)
FILL = (52, 178, 82, 255)
LEVEL = 0.7


def draw(n):
    im = Image.new('RGBA', (n, n), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    t = max(1, round(n / 16))                 # outline thickness
    bw = round(n * 0.56)
    bw += (n - bw) % 2                        # same margin left and right
    x0 = (n - bw) // 2
    ch = max(2, round(n * 0.1))               # terminal height
    cw = round(bw * 0.46)
    cw += (bw - cw) % 2
    cx = x0 + (bw - cw) // 2
    y0, y1 = ch, n - 1
    r = 0 if n < 32 else round(n / 14)
    d.rectangle([cx, 0, cx + cw - 1, ch], fill=OUTLINE)
    d.rounded_rectangle([x0, y0, x0 + bw - 1, y1], radius=r, fill=OUTLINE)
    ix0, iy0, ix1, iy1 = x0 + t, y0 + t, x0 + bw - 1 - t, y1 - t
    d.rounded_rectangle([ix0, iy0, ix1, iy1], radius=max(0, r - t), fill=INSIDE)
    gap = 0 if n < 24 else max(1, round(n / 32))   # light line between the outline and the charge
    ih = iy1 - iy0 + 1 - 2 * gap
    fh = max(1, round(ih * LEVEL))
    d.rounded_rectangle([ix0 + gap, iy1 - gap - fh + 1, ix1 - gap, iy1 - gap], radius=max(0, r - t - gap), fill=FILL)
    return im


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), 'battery.ico')
    ims = [draw(n) for n in SIZES]
    ims[-1].save(out, format='ICO', sizes=[(n, n) for n in SIZES], append_images=ims[:-1])
    print('written', out, ', '.join(str(n) for n in SIZES))


if __name__ == '__main__':
    main()
