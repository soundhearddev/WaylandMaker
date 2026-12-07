#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0
"""Make data/font.ttf: the tile needs about forty characters, not the 1262 glyphs
(270 kB) of Ubuntu Bold. This keeps printable ASCII, the em dash, the ellipsis and
the degree sign, with the TrueType hinting, so the text is pixel for pixel what the
full font draws (checked with --snapshot on every page and size). The font is then
about 24 kB, and so is what the program has to keep in memory for it.

    pip install fonttools
    python3 tools/subset-font.py Ubuntu-B.ttf data/font.ttf

The Ubuntu Font Licence 1.0 lets you modify the font if the result carries another
name; the copyright and licence notices stay in the file.
"""
import sys

from fontTools import subset
from fontTools.ttLib import TTFont

if len(sys.argv) != 3:
    sys.exit(__doc__)
src, dst = sys.argv[1:]

opts = subset.Options()
opts.layout_features = []  # glyph by glyph, no kerning or ligatures (text.zig does none)
opts.hinting = True
opts.notdef_outline = True
opts.name_IDs = ["*"]
opts.name_languages = ["*"]
opts.drop_tables += ["DSIG", "GPOS", "GSUB", "GDEF", "kern"]

font = TTFont(src)
sub = subset.Subsetter(opts)
sub.populate(unicodes=list(range(0x20, 0x7F)) + [0x2014, 0x2026, 0x00B0])
sub.subset(font)
if "VDMX" in font:
    del font["VDMX"]  # vertical device metrics, unused by FreeType here

names = {1: "wl-battery Subset", 16: "wl-battery Subset", 4: "wl-battery Subset Bold",
         6: "wl-battery-Subset-Bold", 3: "wl-battery-subset-of-Ubuntu-Bold"}
for rec in font["name"].names:
    if rec.nameID in names:
        rec.string = names[rec.nameID]
font.save(dst)
