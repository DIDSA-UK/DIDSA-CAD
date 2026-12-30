"""The Text tool's font allowlist (see docs/sketcher-overhaul-scope.md
6.2.6) - deliberately its own tiny, OCCT-free module. Every other file in
`app.sketch` (models/schemas/router/profile) imports nothing from OCCT at
all - a layering boundary `app.document.extrude`'s own docstring documents
from the other side ("Knows nothing about Sketch internals..."). Only making
Faces of the letters needs OCCT (see `app.sketch.text_geometry`), so the
fonts, which `schemas.py` checks names against, live here instead.
"""

from dataclasses import dataclass

# v1: a small backend-bundled allowlist, not arbitrary system/uploaded
# fonts - sidesteps a font-management UI and per-font licensing surface
# entirely. Every bundled font file's license must permit redistribution -
# see each font's own fonts/OFL-<name>.txt (all SIL OFL 1.1, from Google's
# own github.com/google/fonts, which explicitly permits bundling/
# redistribution - the license text is identical across fonts, but the
# copyright/attribution notice at the top of each one is font-specific, so
# each font keeps its own copy rather than sharing a single file).
#
# Feedback round: expanded from Open Sans alone to a small set spanning
# different registers a mechanical/engineering drawing might reasonably
# want - a second humanist sans (Lato) and a third, more geometric one
# (Fira Sans), a serif (IBM Plex Serif), two monospace options for
# tabular/dimension-style labeling (IBM Plex Mono, Space Mono), a
# condensed technical/display face (Rajdhani), and Roboto itself (the
# de facto default modern UI sans).
#
# **A font's outlines must not overlap, or touch themselves.** Variable
# fonts are drawn from overlapping pieces (Roboto's "A" was three), which a
# screen fills as one shape but OCCT makes several Faces of: letters came
# out in fragments, with their holes filled. So Roboto here is its Regular
# instance with the pieces merged; Open Sans, Michroma and Space Mono had
# the same done for a few accented letters. How (fontTools and skia-pathops,
# on a developer's machine only):
#   font = instantiateVariableFont(font, {"wght": 400, "wdth": 100})  # Roboto
#   removeOverlaps(font)
# `tools/text_fonts/check_font.py` does this, and checks a font before it is added.
# Rajdhani's "*" and Michroma's "m" each came to a point of no width, which
# OCCT cannot cut or raise; a dot 1% of the em or less now fills it.
# Changing a font file is allowed only where its licence reserves no font
# name (read past the first line: PT Sans' says so on the second). The slips
# left in the others are put right when the letters are made: pieces of one
# letter that overlap are joined (`app.sketch.text_geometry`), and very short
# lines closed up (`app.sketch.text_layout`).
# `tests/test_text_shapes.py` measures every font.
#
# 3D-viewport Text tool round (`docs/text-tool-3d-viewport-scope.md` §2.2):
# widened from 8 to 20, adding "simple," "technical," and "decorative"
# registers a nameplate/enclosure-label/engraving use case would
# reasonably want, beyond the original mechanical-drawing-label set above.
# Every new entry is a genuinely static single-weight font file (current
# upstream `google/fonts` now ships several once-static families - Inter,
# Work Sans, Oswald, Cinzel, Playfair Display among them - as variable-
# only, with no `static/` fallback folder any more; those were deliberately
# passed over here rather than adding more variable fonts) - confirmed
# per-file via direct `google/fonts` `METADATA.pb` inspection, not assumed
# from the family name alone. All twelve are SIL OFL 1.1 licensed, same
# terms as the original eight, each with its own copyright-notice-
# specific `fonts/OFL-<name>.txt` copy (see the module-level comment
# above for why one file isn't shared across all of them).
#
# Deliberately excludes connected-script/handwriting faces (Pacifico,
# Dancing Script, and the like) from the decorative set: those are
# designed for glyphs to visually overlap/join, which is exactly the
# shape most likely to produce a self-intersecting or impractically thin
# (paper-thin extrude wall) outline rather than the clean closed profile
# per glyph `text_geometry.py` needs.
#
# Bold and italic (`docs/text-tool-worker-briefs.md`, session A) are fonts
# of their own, from the npm packages `@expo-google-fonts/<family>`, for the
# families that have them. Fira Sans', Open Sans', Roboto's and Space Mono
# Bold's were cleaned with `check_font.py --fix`.


@dataclass(frozen=True)
class FontFamily:
    """One font as the user knows it: the file for each cut, or None for a cut it does not have."""

    name: str
    group: str  # "simple", "technical" or "decorative": how the apps group the list
    regular: str
    bold: str | None = None
    italic: str | None = None
    bold_italic: str | None = None

    def file(self, bold: bool, italic: bool) -> str | None:
        if bold and italic:
            return self.bold_italic
        return self.bold if bold else self.italic if italic else self.regular


def _family(name: str, group: str, stem: str, *, bold: bool = False, italic: bool = False) -> FontFamily:
    return FontFamily(
        name=name,
        group=group,
        regular=f"{stem}-Regular.ttf",
        bold=f"{stem}-Bold.ttf" if bold else None,
        italic=f"{stem}-Italic.ttf" if italic else None,
        bold_italic=f"{stem}-BoldItalic.ttf" if bold and italic else None,
    )


# In the order to show them.
FONT_ALLOWLIST: dict[str, FontFamily] = {
    family.name: family
    for family in (
        # General-purpose
        _family("Open Sans", "simple", "OpenSans", bold=True, italic=True),
        _family("Roboto", "simple", "Roboto", bold=True, italic=True),
        _family("Lato", "simple", "Lato", bold=True, italic=True),
        _family("Fira Sans", "simple", "FiraSans", bold=True, italic=True),
        _family("Barlow", "simple", "Barlow", bold=True, italic=True),
        _family("PT Sans", "simple", "PTSans", bold=True, italic=True),
        # Engineering-drawing register
        _family("IBM Plex Serif", "technical", "IBMPlexSerif", bold=True, italic=True),
        _family("IBM Plex Mono", "technical", "IBMPlexMono", bold=True, italic=True),
        _family("Space Mono", "technical", "SpaceMono", bold=True, italic=True),
        _family("Rajdhani", "technical", "Rajdhani", bold=True),
        _family("Barlow Condensed", "technical", "BarlowCondensed", bold=True, italic=True),
        _family("Aldrich", "technical", "Aldrich"),
        _family("Michroma", "technical", "Michroma"),
        _family("Audiowide", "technical", "Audiowide"),
        _family("Arvo", "technical", "Arvo", bold=True, italic=True),
        _family("Zilla Slab", "technical", "ZillaSlab", bold=True, italic=True),
        # Display
        _family("Bebas Neue", "decorative", "BebasNeue"),
        _family("Bungee", "decorative", "Bungee"),
        _family("Abril Fatface", "decorative", "AbrilFatface"),
        _family("Marcellus", "decorative", "Marcellus"),
    )
}

DEFAULT_FONT = "Open Sans"

# Draws any character the chosen font lacks and this one has ("⌀", arrows). Not a font the user can choose. Noto Sans Symbols, cleaned with
# `check_font.py --fix`.
SYMBOL_FONT_FILE = "NotoSansSymbols-Regular.ttf"
