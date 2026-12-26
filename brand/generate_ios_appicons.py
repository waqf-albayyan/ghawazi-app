#!/usr/bin/env python3
"""Generate the original geometric app icons for the iOS asset catalog."""
from pathlib import Path

from PIL import Image, ImageDraw

BRAND = Path(__file__).resolve().parent
IOS_ASSETS = BRAND.parent / "iOS App/Ghawazi/Resources/Assets.xcassets"
MODES = ("light", "dark", "tinted")
TARGETS = {
    "omr": ("AppIcon", "IconPreview-OMR"),
    "default": ("AppIcon-Spark", "IconPreview-Default"),
    "sar": ("AppIcon-SAR", "IconPreview-SAR"),
    "aed": ("AppIcon-AED", "IconPreview-AED"),
    "usd": ("AppIcon-USD", "IconPreview-USD"),
}

# Each tuple specifies a rounded rectangle on a 64-point canvas and its role in
# the palette. These shapes are original, with no currency artwork or font data.
MOTIFS = {
    "omr": (  # Ascending ledger bars over a rule.
        (14, 32, 22, 42, "ink"),
        (28, 25, 36, 42, "ink"),
        (42, 17, 50, 42, "ink"),
        (14, 48, 50, 52, "accent"),
    ),
    "default": (  # A square spark made of spaced rays.
        (29, 12, 35, 23, "ink"),
        (29, 41, 35, 52, "ink"),
        (12, 29, 23, 35, "ink"),
        (41, 29, 52, 35, "ink"),
        (28, 28, 36, 36, "accent"),
    ),
    "sar": (  # Steps with a separate riser at the top.
        (38, 14, 50, 23, "accent"),
        (26, 27, 50, 36, "ink"),
        (14, 40, 50, 49, "ink"),
    ),
    "aed": (  # A tiling of square and rectangular blocks.
        (14, 14, 34, 31, "ink"),
        (39, 14, 50, 31, "accent"),
        (14, 36, 25, 50, "accent"),
        (30, 36, 50, 50, "ink"),
    ),
    "usd": (  # Two parallel bands with offset ends.
        (13, 18, 41, 29, "ink"),
        (46, 18, 51, 29, "accent"),
        (13, 35, 18, 46, "accent"),
        (23, 35, 51, 46, "ink"),
    ),
}
PALETTES = {
    "light": {"ground": "#0F4733", "ink": "#F6F7F4", "accent": "#E6BA58"},
    "dark": {"ground": "#122822", "ink": "#DAEDE3", "accent": "#E6BA58"},
    "tinted": {"ground": "#1C1C1C", "ink": "#F6F6F6", "accent": "#BEBEBE"},
}


def render(variant, mode, size):
    """Draw at a fixed high resolution before filtering to the target size."""
    scale = 16
    palette = PALETTES[mode]
    image = Image.new("RGB", (64 * scale, 64 * scale), palette["ground"])
    draw = ImageDraw.Draw(image)
    for left, top, right, bottom, role in MOTIFS[variant]:
        draw.rounded_rectangle(
            (left * scale, top * scale, right * scale - 1, bottom * scale - 1),
            radius=2 * scale,
            fill=palette[role],
        )
    return image if size == image.width else image.resize((size, size), Image.Resampling.LANCZOS)


def main():
    for variant, (app_icon, preview) in TARGETS.items():
        for mode in MODES:
            target = IOS_ASSETS / f"{app_icon}.appiconset" / f"icon_1024_{mode}.png"
            render(variant, mode, 1024).save(target)
        preview_path = IOS_ASSETS / f"{preview}.imageset" / "icon_180.png"
        render(variant, "light", 180).save(preview_path)


if __name__ == "__main__":
    main()
