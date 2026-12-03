#!/usr/bin/env python3
"""
Generate Dictator icons.

Concept: classic broadcast microphone with a "Great Dictator" toothbrush
mustache on the grille. Two outputs:

  1. Menu bar template (black silhouette + alpha) at @1x/@2x/@3x.
  2. App icon at every .iconset size on a red squircle background.

Run from project root:  python3 Resources/scripts/gen_icons.py
"""
from __future__ import annotations
import math
import os
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parents[2]
RES = ROOT / "Resources"
ICONSET = RES / "AppIcon.iconset"
MENUBAR = RES / "MenuBarIcon"


# ---------- shape helpers ----------

def squircle_mask(size: int, radius_ratio: float = 0.2237) -> Image.Image:
    """macOS Big Sur+ app icon corner radius is ~22.37% of the icon size."""
    r = int(size * radius_ratio)
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, size - 1, size - 1), radius=r, fill=255)
    return mask


def vgradient(size: int, top: tuple, bottom: tuple) -> Image.Image:
    img = Image.new("RGB", (size, size), top)
    px = img.load()
    for y in range(size):
        t = y / max(1, size - 1)
        r = int(top[0] + (bottom[0] - top[0]) * t)
        g = int(top[1] + (bottom[1] - top[1]) * t)
        b = int(top[2] + (bottom[2] - top[2]) * t)
        for x in range(size):
            px[x, y] = (r, g, b)
    return img


# ---------- the mic-with-mustache, drawn into an RGBA canvas ----------

def draw_mic(
    canvas_size: int,
    body_color: tuple,
    grille_line_color: tuple,
    mustache_color: tuple,
    *,
    shine: bool = True,
    pad_ratio: float = 0.16,
) -> Image.Image:
    """
    Draw the mic centered in a transparent canvas.

    Coordinates are computed from `canvas_size` so the shape scales cleanly
    from a 16px menubar to a 1024px app icon.
    """
    img = Image.new("RGBA", (canvas_size, canvas_size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)

    cx = canvas_size / 2
    pad = canvas_size * pad_ratio

    # Studio-mic capsule (tall pill), 🎙 emoji silhouette. No holder.
    mic_w = canvas_size * 0.42
    mic_top = pad
    mic_bot = canvas_size - pad
    mic_h = mic_bot - mic_top
    mic_x0 = cx - mic_w / 2
    mic_x1 = cx + mic_w / 2

    # --- capsule body (rounded rectangle — flatter top/bottom than a full pill)
    d.rounded_rectangle(
        (mic_x0, mic_top, mic_x1, mic_bot),
        radius=mic_w * 0.38,
        fill=body_color,
    )

    # --- grille horizontal lines (broadcast-mic texture)
    line_count = 4
    line_thickness = max(1, int(canvas_size * 0.013))
    line_inset_x = mic_w * 0.18
    region_top = mic_top + mic_h * 0.20
    region_bot = mic_top + mic_h * 0.46
    if line_count > 1 and region_bot > region_top:
        step = (region_bot - region_top) / (line_count - 1)
        for i in range(line_count):
            y = region_top + i * step
            d.rounded_rectangle(
                (mic_x0 + line_inset_x, y - line_thickness / 2,
                 mic_x1 - line_inset_x, y + line_thickness / 2),
                radius=line_thickness,
                fill=grille_line_color,
            )

    # --- mustache (narrow toothbrush + vertical hair striations)
    mu_w = mic_w * 0.255
    mu_h = mic_h * 0.10
    mu_cy = mic_top + mic_h * 0.62
    mu_x0 = cx - mu_w / 2
    mu_y0 = mu_cy - mu_h / 2
    mu_x1 = cx + mu_w / 2
    mu_y1 = mu_cy + mu_h / 2
    d.rounded_rectangle((mu_x0, mu_y0, mu_x1, mu_y1), radius=mu_h * 0.16, fill=mustache_color)
    if canvas_size >= 64:
        stripe_w = max(1.5, mu_w * 0.020)
        offsets = [-0.34, -0.20, -0.07, 0.07, 0.20, 0.34]
        lengths = [0.50, 0.75, 0.88, 0.88, 0.75, 0.50]
        for off, lf in zip(offsets, lengths):
            sx = cx + off * mu_w - stripe_w / 2
            gap_top = mu_y1 - mu_h * 0.05 - mu_h * 0.85 * lf
            gap_bot = mu_y1 - mu_h * 0.05
            d.rounded_rectangle(
                (sx, gap_top, sx + stripe_w, gap_bot),
                radius=stripe_w * 0.5,
                fill=body_color,
            )

    # --- subtle shine highlight on the left edge of the capsule
    if shine and canvas_size >= 64:
        shine_layer = Image.new("RGBA", img.size, (0, 0, 0, 0))
        sd = ImageDraw.Draw(shine_layer)
        sx0 = mic_x0 + mic_w * 0.08
        sx1 = mic_x0 + mic_w * 0.22
        sy0 = mic_top + mic_h * 0.06
        sy1 = mic_bot - mic_h * 0.10
        sd.rounded_rectangle(
            (sx0, sy0, sx1, sy1),
            radius=(sx1 - sx0) / 2,
            fill=(255, 255, 255, 50),
        )
        shine_layer = shine_layer.filter(ImageFilter.GaussianBlur(canvas_size * 0.018))
        body_mask = Image.new("L", img.size, 0)
        ImageDraw.Draw(body_mask).rounded_rectangle(
            (mic_x0, mic_top, mic_x1, mic_bot), radius=mic_w / 2, fill=255
        )
        img.alpha_composite(Image.composite(shine_layer, Image.new("RGBA", img.size, (0, 0, 0, 0)), body_mask))

    return img


# ---------- outputs ----------

def render_menubar_template(size: int, out: Path) -> None:
    """Black-on-alpha silhouette. macOS recolors via NSImage `isTemplate = true`."""
    img = draw_mic(
        size,
        body_color=(0, 0, 0, 255),
        grille_line_color=(0, 0, 0, 0),   # punch lines back to transparent
        mustache_color=(0, 0, 0, 255),
        shine=False,
        pad_ratio=0.10,
    )
    out.parent.mkdir(parents=True, exist_ok=True)
    img.save(out, "PNG")


def render_menubar_template_with_lines(size: int, out: Path) -> None:
    """
    Black silhouette template. Grille lines and the mustache are *cut out* of
    the black body so they read as relief shapes on both light and dark
    menubars (macOS recolors via `isTemplate = true`).
    """
    img = draw_mic(
        size,
        body_color=(0, 0, 0, 255),
        grille_line_color=(0, 0, 0, 0),
        mustache_color=(0, 0, 0, 255),
        shine=False,
        pad_ratio=0.10,
    )
    d = ImageDraw.Draw(img)
    cx = size / 2
    pad = size * 0.10
    # mirror the capsule layout from draw_mic
    mic_w = size * 0.42
    mic_top = pad
    mic_bot = size - pad
    mic_h = mic_bot - mic_top
    mic_x0 = cx - mic_w / 2
    mic_x1 = cx + mic_w / 2

    # carve grille lines as transparent stripes (only at @3x where they read)
    if size >= 48:
        line_count = 3
        line_thickness = max(1, int(size * 0.025))
        line_inset_x = mic_w * 0.22
        region_top = mic_top + mic_h * 0.20
        region_bot = mic_top + mic_h * 0.46
        step = (region_bot - region_top) / (line_count - 1)
        for i in range(line_count):
            y = region_top + i * step
            d.rounded_rectangle(
                (mic_x0 + line_inset_x, y - line_thickness / 2,
                 mic_x1 - line_inset_x, y + line_thickness / 2),
                radius=line_thickness,
                fill=(0, 0, 0, 0),
            )

    # carve toothbrush mustache, then re-stamp thin black vertical "hair"
    # tabs inside it so it reads as a striped mustache at @2x/@3x.
    mu_w = mic_w * 0.255
    mu_h = mic_h * 0.10
    mu_cy = mic_top + mic_h * 0.62
    mu_x0 = cx - mu_w / 2
    mu_y0 = mu_cy - mu_h / 2
    mu_x1 = cx + mu_w / 2
    mu_y1 = mu_cy + mu_h / 2
    d.rounded_rectangle((mu_x0, mu_y0, mu_x1, mu_y1), radius=mu_h * 0.16, fill=(0, 0, 0, 0))
    if size >= 48:
        stripe_w = max(1.5, mu_w * 0.05)
        offsets = [-0.36, -0.22, -0.08, 0.08, 0.22, 0.36]
        lengths = [0.55, 0.78, 0.88, 0.88, 0.78, 0.55]
        for off, lf in zip(offsets, lengths):
            sx = cx + off * mu_w - stripe_w / 2
            gap_top = mu_y1 - mu_h * 0.05 - mu_h * 0.85 * lf
            gap_bot = mu_y1 - mu_h * 0.05
            d.rounded_rectangle(
                (sx, gap_top, sx + stripe_w, gap_bot),
                radius=stripe_w * 0.5,
                fill=(0, 0, 0, 255),
            )

    out.parent.mkdir(parents=True, exist_ok=True)
    img.save(out, "PNG")


def render_app_icon(size: int, out: Path) -> None:
    # squircle background with vertical gradient (deep red → darker burgundy)
    bg = vgradient(size, top=(196, 38, 46), bottom=(124, 18, 28)).convert("RGBA")
    # subtle radial highlight near top-left for depth
    highlight = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    hd = ImageDraw.Draw(highlight)
    hr = int(size * 0.55)
    hd.ellipse(
        (-int(size * 0.10), -int(size * 0.20), hr, hr),
        fill=(255, 255, 255, 38),
    )
    highlight = highlight.filter(ImageFilter.GaussianBlur(size * 0.08))
    bg.alpha_composite(highlight)

    # mic in cream/gold
    mic = draw_mic(
        size,
        body_color=(245, 226, 178, 255),       # warm cream
        grille_line_color=(168, 132, 70, 255), # darker brass (unused, no grille lines)
        mustache_color=(28, 28, 28, 255),
        shine=False,
        pad_ratio=0.16,
    )

    # drop shadow under the mic
    shadow_src = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    shadow_src.paste((0, 0, 0, 130), mask=mic.split()[3])
    shadow = shadow_src.filter(ImageFilter.GaussianBlur(size * 0.02))
    offset = int(size * 0.012)
    bg.alpha_composite(shadow, (0, offset))
    bg.alpha_composite(mic)

    # apply squircle mask
    out_img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    out_img.paste(bg, (0, 0), squircle_mask(size))

    out.parent.mkdir(parents=True, exist_ok=True)
    out_img.save(out, "PNG")


# ---------- driver ----------

ICONSET_SIZES = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]


def main() -> None:
    print(f"==> writing menubar template PNGs to {MENUBAR}")
    render_menubar_template_with_lines(18, MENUBAR / "MenuBarIcon.png")
    render_menubar_template_with_lines(36, MENUBAR / "MenuBarIcon@2x.png")
    render_menubar_template_with_lines(54, MENUBAR / "MenuBarIcon@3x.png")
    # standalone large preview (for README/marketing)
    render_menubar_template_with_lines(512, MENUBAR / "MenuBarIcon-preview.png")

    print(f"==> writing iconset PNGs to {ICONSET}")
    for name, size in ICONSET_SIZES:
        render_app_icon(size, ICONSET / name)
    # standalone 1024 preview
    render_app_icon(1024, RES / "AppIcon-preview.png")

    print("done")


if __name__ == "__main__":
    main()
