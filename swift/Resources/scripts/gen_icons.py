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


def vstops_gradient(size: int, stops: list) -> Image.Image:
    """Multi-stop vertical gradient. `stops` = [(offset 0..1, (r,g,b)), ...]."""
    img = Image.new("RGB", (size, size), stops[0][1])
    px = img.load()
    sorted_stops = sorted(stops, key=lambda s: s[0])
    for y in range(size):
        t = y / max(1, size - 1)
        c = sorted_stops[-1][1]
        for i in range(len(sorted_stops) - 1):
            t0, c0 = sorted_stops[i]
            t1, c1 = sorted_stops[i + 1]
            if t0 <= t <= t1:
                u = (t - t0) / max(1e-6, t1 - t0)
                c = (
                    int(c0[0] + (c1[0] - c0[0]) * u),
                    int(c0[1] + (c1[1] - c0[1]) * u),
                    int(c0[2] + (c1[2] - c0[2]) * u),
                )
                break
        for x in range(size):
            px[x, y] = c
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
    body_gradient: list | None = None,
) -> Image.Image:
    """
    Draw the mic centered in a transparent canvas.

    If `body_gradient` is given (list of (offset, (r,g,b)) stops), the body
    + holder are repainted with that vertical gradient using the body
    silhouette's alpha as a mask — producing a metallic look.
    """
    img = Image.new("RGBA", (canvas_size, canvas_size), (0, 0, 0, 0))
    cx = canvas_size / 2
    pad = canvas_size * pad_ratio

    mic_w = canvas_size * 0.42
    mic_top = pad
    mic_bot = canvas_size - pad
    mic_h = mic_bot - mic_top
    mic_x0 = cx - mic_w / 2
    mic_x1 = cx + mic_w / 2
    capsule_r = mic_w * 0.38

    # holder geometry
    holder_thick = max(2, int(canvas_size * 0.028))
    holder_gap = canvas_size * 0.010
    arm_x_left = mic_x0 - holder_gap - holder_thick
    arm_x_right = mic_x1 + holder_gap
    arm_top = mic_top + mic_h * 0.55
    arm_bot = mic_bot - capsule_r * 0.10
    arc_x0 = arm_x_left
    arc_x1 = arm_x_right + holder_thick
    arc_h = canvas_size * 0.05

    # 1. Body silhouette layer (capsule + holder), solid `body_color`.
    body = Image.new("RGBA", img.size, (0, 0, 0, 0))
    bd = ImageDraw.Draw(body)
    bd.rounded_rectangle((mic_x0, mic_top, mic_x1, mic_bot), radius=capsule_r, fill=body_color)
    bd.rounded_rectangle(
        (arm_x_left, arm_top, arm_x_left + holder_thick, arm_bot),
        radius=holder_thick / 2, fill=body_color,
    )
    bd.rounded_rectangle(
        (arm_x_right, arm_top, arm_x_right + holder_thick, arm_bot),
        radius=holder_thick / 2, fill=body_color,
    )
    bd.arc(
        (arc_x0, arm_bot - arc_h, arc_x1, arm_bot + arc_h),
        start=0, end=180, fill=body_color, width=holder_thick,
    )

    # 2. If a gradient is requested, replace body color with the gradient,
    #    keeping the body's anti-aliased alpha intact.
    if body_gradient:
        grad_rgb = vstops_gradient(canvas_size, body_gradient).convert("RGBA")
        alpha = body.split()[3]
        body = Image.new("RGBA", img.size, (0, 0, 0, 0))
        body.paste(grad_rgb, (0, 0), mask=alpha)

    img.alpha_composite(body)

    # 3. Grille horizontal lines (drawn over body so they tint with line color).
    d = ImageDraw.Draw(img)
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

    # 4. Mustache as a separate layer: rectangle filled with mustache_color,
    #    hair stripes are punched as alpha cutouts so the body+gradient shows
    #    through correctly.
    mu_w = mic_w * 0.255
    mu_h = mic_h * 0.10
    mu_cy = mic_top + mic_h * 0.62
    mu_x0 = cx - mu_w / 2
    mu_y0 = mu_cy - mu_h / 2
    mu_x1 = cx + mu_w / 2
    mu_y1 = mu_cy + mu_h / 2
    mu_layer = Image.new("RGBA", img.size, (0, 0, 0, 0))
    md = ImageDraw.Draw(mu_layer)
    md.rounded_rectangle((mu_x0, mu_y0, mu_x1, mu_y1), radius=mu_h * 0.16, fill=mustache_color)
    if canvas_size >= 64:
        stripe_w = max(1.5, mu_w * 0.020)
        offsets = [-0.34, -0.20, -0.07, 0.07, 0.20, 0.34]
        lengths = [0.50, 0.75, 0.88, 0.88, 0.75, 0.50]
        for off, lf in zip(offsets, lengths):
            sx = cx + off * mu_w - stripe_w / 2
            gap_top = mu_y1 - mu_h * 0.05 - mu_h * 0.85 * lf
            gap_bot = mu_y1 - mu_h * 0.05
            md.rounded_rectangle(
                (sx, gap_top, sx + stripe_w, gap_bot),
                radius=stripe_w * 0.5,
                fill=(0, 0, 0, 0),
            )
    img.alpha_composite(mu_layer)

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
    Outline-style template image for the macOS menubar. Geometry mirrors the
    colored app icon exactly (same pad_ratio, capsule, holder proportions) so
    the silhouette is one-to-one with `render_app_icon`. The body is drawn as
    a stroked outline instead of filled; macOS recolors the template based on
    light/dark menubar via `NSImage.isTemplate = true`.
    """
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    black = (0, 0, 0, 255)

    cx = size / 2
    # Same geometry as draw_mic / render_app_icon — keeps silhouettes identical.
    pad = size * 0.02
    mic_w = size * 0.42
    mic_top = pad
    mic_bot = size - pad
    mic_h = mic_bot - mic_top
    mic_x0 = cx - mic_w / 2
    mic_x1 = cx + mic_w / 2
    capsule_r = mic_w * 0.38

    body_stroke = max(2, int(size * 0.06))

    # 1. Capsule outline
    d.rounded_rectangle(
        (mic_x0, mic_top, mic_x1, mic_bot),
        radius=capsule_r,
        outline=black,
        width=body_stroke,
    )

    # 2. Grille horizontal lines (same positions as color icon)
    if size >= 32:
        line_count = 4
        line_thickness = max(1, int(size * 0.035))
        line_inset_x = mic_w * 0.18
        region_top = mic_top + mic_h * 0.20
        region_bot = mic_top + mic_h * 0.46
        step = (region_bot - region_top) / (line_count - 1)
        for i in range(line_count):
            y = region_top + i * step
            d.rounded_rectangle(
                (mic_x0 + line_inset_x, y - line_thickness / 2,
                 mic_x1 - line_inset_x, y + line_thickness / 2),
                radius=line_thickness,
                fill=black,
            )

    # 3. Mustache (same toothbrush as color icon — solid filled)
    mu_w = mic_w * 0.255
    mu_h = mic_h * 0.10
    mu_cy = mic_top + mic_h * 0.62
    d.rounded_rectangle(
        (cx - mu_w / 2, mu_cy - mu_h / 2, cx + mu_w / 2, mu_cy + mu_h / 2),
        radius=mu_h * 0.18,
        fill=black,
    )

    # 4. U-holder — same geometry as draw_mic.
    holder_thick = max(2, int(size * 0.028))
    holder_gap = size * 0.010
    arm_x_left = mic_x0 - holder_gap - holder_thick
    arm_x_right = mic_x1 + holder_gap
    arm_top = mic_top + mic_h * 0.55
    arm_bot = mic_bot - capsule_r * 0.10
    arc_x0 = arm_x_left
    arc_x1 = arm_x_right + holder_thick
    arc_h = size * 0.05
    d.rounded_rectangle(
        (arm_x_left, arm_top, arm_x_left + holder_thick, arm_bot),
        radius=holder_thick / 2, fill=black,
    )
    d.rounded_rectangle(
        (arm_x_right, arm_top, arm_x_right + holder_thick, arm_bot),
        radius=holder_thick / 2, fill=black,
    )
    d.arc(
        (arc_x0, arm_bot - arc_h, arc_x1, arm_bot + arc_h),
        start=0, end=180,
        fill=black, width=holder_thick,
    )

    out.parent.mkdir(parents=True, exist_ok=True)
    img.save(out, "PNG")


def render_menubar_no_mic(size: int, out: Path) -> None:
    """
    "No microphone access" variant: same outlined silhouette, but rendered as
    a fixed-color image (not a template) with a small red badge in the
    bottom-right corner. Drawn in dark gray so it stays readable on both
    light and dark menubars without auto-tinting.

    Loaded in Swift with `isTemplate = false` so the red dot doesn't get
    flattened to monochrome.
    """
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    # mid gray that stays visible on light + dark menubars
    fg = (110, 110, 110, 255)
    badge = (255, 59, 48, 255)  # systemRed

    cx = size / 2
    pad = size * 0.02
    mic_w = size * 0.42
    mic_top = pad
    mic_bot = size - pad
    mic_h = mic_bot - mic_top
    mic_x0 = cx - mic_w / 2
    mic_x1 = cx + mic_w / 2
    capsule_r = mic_w * 0.38

    body_stroke = max(2, int(size * 0.06))

    d.rounded_rectangle(
        (mic_x0, mic_top, mic_x1, mic_bot),
        radius=capsule_r, outline=fg, width=body_stroke,
    )
    if size >= 32:
        line_count = 4
        line_thickness = max(1, int(size * 0.035))
        line_inset_x = mic_w * 0.18
        region_top = mic_top + mic_h * 0.20
        region_bot = mic_top + mic_h * 0.46
        step = (region_bot - region_top) / (line_count - 1)
        for i in range(line_count):
            y = region_top + i * step
            d.rounded_rectangle(
                (mic_x0 + line_inset_x, y - line_thickness / 2,
                 mic_x1 - line_inset_x, y + line_thickness / 2),
                radius=line_thickness, fill=fg,
            )
    mu_w = mic_w * 0.255
    mu_h = mic_h * 0.10
    mu_cy = mic_top + mic_h * 0.62
    d.rounded_rectangle(
        (cx - mu_w / 2, mu_cy - mu_h / 2, cx + mu_w / 2, mu_cy + mu_h / 2),
        radius=mu_h * 0.18, fill=fg,
    )

    holder_thick = max(2, int(size * 0.028))
    holder_gap = size * 0.010
    arm_x_left = mic_x0 - holder_gap - holder_thick
    arm_x_right = mic_x1 + holder_gap
    arm_top = mic_top + mic_h * 0.55
    arm_bot = mic_bot - capsule_r * 0.10
    arc_x0 = arm_x_left
    arc_x1 = arm_x_right + holder_thick
    arc_h = size * 0.05
    d.rounded_rectangle(
        (arm_x_left, arm_top, arm_x_left + holder_thick, arm_bot),
        radius=holder_thick / 2, fill=fg,
    )
    d.rounded_rectangle(
        (arm_x_right, arm_top, arm_x_right + holder_thick, arm_bot),
        radius=holder_thick / 2, fill=fg,
    )
    d.arc(
        (arc_x0, arm_bot - arc_h, arc_x1, arm_bot + arc_h),
        start=0, end=180, fill=fg, width=holder_thick,
    )

    # red badge — bottom-right corner. Sized so it reads as a "notification dot"
    # alongside other macOS badges (~1/3 of the icon).
    if size >= 18:
        badge_d = max(6, int(size * 0.36))
        bx0 = size - badge_d - max(1, int(size * 0.02))
        by0 = size - badge_d - max(1, int(size * 0.02))
        # subtle white halo so the dot stays visible against any silhouette overlap
        d.ellipse(
            (bx0 - 1, by0 - 1, bx0 + badge_d + 1, by0 + badge_d + 1),
            fill=(255, 255, 255, 230),
        )
        d.ellipse((bx0, by0, bx0 + badge_d, by0 + badge_d), fill=badge)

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

    # mic in brushed steel — moderate-contrast stops: clear specular bands
    # for metallic feel without the harsh chrome-poster look.
    chrome_stops = [
        (0.00, (150, 155, 165)),
        (0.10, (240, 244, 248)),  # specular highlight near top
        (0.30, (110, 115, 125)),  # shadow band
        (0.50, (190, 195, 205)),
        (0.70, (225, 230, 238)),  # second specular
        (0.85, (105, 110, 120)),  # shadow near bottom
        (1.00, (140, 145, 155)),
    ]
    mic = draw_mic(
        size,
        body_color=(200, 200, 210, 255),       # placeholder; gets replaced by gradient
        grille_line_color=(55, 58, 65, 255),   # dark steel grille lines
        mustache_color=(28, 28, 28, 255),
        shine=False,
        pad_ratio=0.16,
        body_gradient=chrome_stops,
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
    render_menubar_template_with_lines(512, MENUBAR / "MenuBarIcon-preview.png")

    print(f"==> writing no-mic variant PNGs to {MENUBAR}")
    render_menubar_no_mic(18, MENUBAR / "MenuBarIcon-NoMic.png")
    render_menubar_no_mic(36, MENUBAR / "MenuBarIcon-NoMic@2x.png")
    render_menubar_no_mic(54, MENUBAR / "MenuBarIcon-NoMic@3x.png")
    render_menubar_no_mic(512, MENUBAR / "MenuBarIcon-NoMic-preview.png")

    print(f"==> writing iconset PNGs to {ICONSET}")
    for name, size in ICONSET_SIZES:
        render_app_icon(size, ICONSET / name)
    # standalone 1024 preview
    render_app_icon(1024, RES / "AppIcon-preview.png")

    print("done")


if __name__ == "__main__":
    main()
