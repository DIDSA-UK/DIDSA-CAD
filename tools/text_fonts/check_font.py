"""Checks a font file before it is bundled for sketch Text (`backend/app/sketch/text_fonts.py` says why its outlines must not overlap).

    pip install fonttools skia-pathops
    python tools/text_fonts/check_font.py Some-Regular.ttf            # report only
    python tools/text_fonts/check_font.py Some-Regular.ttf --fix      # also merge the overlaps, in place

It prints the characters whose outlines overlap or run the wrong way, and the area to put in `TRUE_AREA` in
`backend/tests/test_text_shapes.py`. `--fix` first turns a variable font into its default instance.
Do not use `--fix` on a font whose licence reserves its name ("with Reserved Font Name ..." in the first line of its OFL file).
An outline that only TOUCHES itself is not found here: `test_every_character_has_the_area_its_font_drew` finds it."""

import sys
import unicodedata

import pathops
from fontTools.ttLib import TTFont
from fontTools.ttLib.removeOverlaps import removeOverlaps
from fontTools.varLib.instancer import instantiateVariableFont


def main(path: str, fix: bool) -> None:
    font = TTFont(path, recalcTimestamp=False)
    glyphs, characters, em = font.getGlyphSet(), font.getBestCmap(), font["head"].unitsPerEm
    overlapping, area = [], 0.0
    for code, name in sorted(characters.items()):
        if code < 33 or unicodedata.category(chr(code))[0] in "CMZ":
            continue
        outline = pathops.Path()
        glyphs[name].draw(outline.getPen(glyphSet=glyphs))
        drawn = abs(outline.area)
        outline.simplify(fix_winding=True)
        filled = abs(outline.area)
        if abs(drawn - filled) > max(2, 0.0005 * filled):
            overlapping.append(chr(code))
        if code < 127:
            area += filled / em**2
    print(f"{path}: variable: {'fvar' in font}; overlapping: {len(overlapping)} {''.join(overlapping)}")
    print(f"TRUE_AREA: {area:.4f}")
    if fix:
        if "fvar" in font:
            font = instantiateVariableFont(font, {axis.axisTag: axis.defaultValue for axis in font["fvar"].axes})
        removeOverlaps(font)
        font.save(path)
        print("fixed; run it again to see what is left")


if __name__ == "__main__":
    main(sys.argv[1], "--fix" in sys.argv[2:])
