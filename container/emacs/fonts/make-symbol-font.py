"""Build NeomoonSymbols.ttf for the phone from Noto Sans Symbols 2 (OFL).

Android Emacs draws only TrueType (glyf) outlines, and nixpkgs ships Symbols 2 as
CFF (.otf), which it cannot draw.  This converts the outlines to quadratic ones and
keeps only the glyphs the phone UI uses, under the family name "Neomoon Symbols".

  nix shell --impure --expr 'with (builtins.getFlake "nixpkgs").legacyPackages.${builtins.currentSystem}; \
    python3.withPackages (p: [p.fonttools p.brotli])' -c \
    python3 -I make-symbol-font.py SRC.otf NeomoonSymbols.ttf
"""
import sys
from fontTools.ttLib import TTFont, newTable
from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools import subset

CHARS = ("✓✗⚠⏸⏻⌘∴⊖⊟↗◌▰▱▸⏳◉➤☐☑⏺⎘✎✉☰⚙↺🖥💻⏹○◔◑◕▁▂▃▄▆▇▒▓"
         + "".join(chr(c) for c in range(0x2800, 0x2900)))


def to_glyf(font):
    order = font.getGlyphOrder()
    gs = font.getGlyphSet()
    glyphs = {}
    for name in order:
        pen = TTGlyphPen(gs)
        gs[name].draw(Cu2QuPen(pen, 1.0, reverse_direction=True))
        glyphs[name] = pen.glyph()
    font["loca"] = newTable("loca")
    font["glyf"] = glyf = newTable("glyf")
    glyf.glyphOrder = order
    glyf.glyphs = glyphs
    del font["CFF "]
    if "VORG" in font:
        del font["VORG"]
    maxp = font["maxp"]
    maxp.tableVersion = 0x00010000
    for k in ("maxZones", "maxTwilightPoints", "maxStorage", "maxFunctionDefs",
              "maxInstructionDefs", "maxStackElements", "maxSizeOfInstructions",
              "maxComponentElements"):
        setattr(maxp, k, 0)
    maxp.maxZones = 1
    font["head"].glyphDataFormat = 0
    font["post"].formatType = 3.0
    font.sfntVersion = "\x00\x01\x00\x00"


PHONE = 0xE900  # private use: Symbols 2 has no mobile phone


def add_phone(font):
    """Draw a phone (outlined body, screen cut out, home dot) at U+E900."""
    em = font["head"].unitsPerEm
    w, h = round(em * 0.56), round(em * 0.86)
    x0, y0 = round(em * 0.1), round(em * -0.08)
    t = round(em * 0.06)
    pen = TTGlyphPen(None)

    def box(x1, y1, x2, y2, outer):
        pts = [(x1, y1), (x1, y2), (x2, y2), (x2, y1)]
        pts = pts if outer else pts[::-1]  # TrueType: outer clockwise, holes counter
        pen.moveTo(pts[0])
        for p in pts[1:]:
            pen.lineTo(p)
        pen.closePath()

    box(x0, y0, x0 + w, y0 + h, True)
    box(x0 + t, y0 + 4 * t, x0 + w - t, y0 + h - 2 * t, False)
    d = round(t * 0.7)
    cx, cy = x0 + w // 2, y0 + 2 * t
    box(cx - d, cy - d, cx + d, cy + d, True)
    name = "neom_phone"
    order = font.getGlyphOrder() + [name]
    font.setGlyphOrder(order)
    font["glyf"].glyphOrder = order
    font["glyf"].glyphs[name] = pen.glyph()
    font["hmtx"].metrics[name] = (x0 * 2 + w, x0)
    for table in font["cmap"].tables:
        if table.isUnicode():
            table.cmap[PHONE] = name
    font["maxp"].numGlyphs = len(order)
    font["hhea"].numberOfHMetrics = len(order)


def main(src, dst):
    font = TTFont(src)
    opts = subset.Options()
    opts.layout_features = []
    opts.name_IDs = [0, 1, 2, 3, 4, 5, 6, 13, 14]
    opts.notdef_outline = True
    opts.glyph_names = False
    sub = subset.Subsetter(opts)
    sub.populate(text=CHARS)
    sub.subset(font)
    to_glyf(font)
    names = {1: "Neomoon Symbols", 16: "Neomoon Symbols", 4: "Neomoon Symbols",
             6: "NeomoonSymbols-Regular",
             3: "NeomoonSymbols-Regular (subset of Noto Sans Symbols 2)"}
    for rec in font["name"].names:
        if rec.nameID in names:
            rec.string = names[rec.nameID]
    font.save(dst)
    font = TTFont(dst)  # reload: the saved tables take the added glyph cleanly
    add_phone(font)
    font.save(dst)


main(*sys.argv[1:])
