"""Copies the section tables out of the publishers' PDFs into backend/app/sections/data/*.json.

    python -I tools/section_tables.py <folder holding only the PDFs> backend/app/sections/data

Needs `pdftotext` (poppler-utils) and `pdfplumber`. The PDFs are not in the repository (data/README.md names them). No dimension or mass is typed
here: what is typed is the page numbers and column layouts, the corner radius rules the Blue Book states for tubes, the two flange slopes the
ArcelorMittal sheet states for UPN, 25.4 mm to the inch, and the densities the published masses are checked at.

It prints every row that does not fit its published mass, every place two publishers differ and every size it leaves out."""

import json
import math
import re
import subprocess
import sys
from pathlib import Path

import pdfplumber

PDFS, OUT = Path(sys.argv[1]), Path(sys.argv[2])


def pdf(part: str) -> Path:
    found = [p for p in PDFS.glob("*.pdf") if part.lower() in p.name.lower()]
    assert len(found) == 1, (part, found)
    return found[0]


def pages(part: str) -> list[str]:
    text = subprocess.run(["pdftotext", "-layout", str(pdf(part)), "-"], capture_output=True, check=True).stdout
    return [""] + text.decode("utf-8", "replace").split("\f")  # pages[n] is page n


AM, BLUE, STOCK = pages("Sections_MB_ArcelorMittal"), pages("SCI_P363"), pages("steelproductguide")
BS_IPE, BS_HE, MONT = pages("european-ipe"), pages("european-he"), pages("UPE-Datasheet")

SRC_AM = "ArcelorMittal Europe, Sections and Merchant Bars sales programme 2024-1"
SRC_BLUE = "SCI P363, Steel Building Design: Design Data (Blue Book), reprinted March 2015"
SRC_STOCK = "bmsteel Steel Stock Guide (2021)"
SRC_BS_IPE = "British Steel, European sections: IPE datasheet CEISD:ENG:082021"
SRC_BS_HE = "British Steel, European sections: HE datasheet CEHSD:ENG:082021"
SRC_MONT = "Montanstahl AG, UPE channels, stainless steel laser welded profiles"
SRC_AALCO = "Aalco Stocklist, issue 17 (July 2026)"

log: list[str] = []


def num(text: str) -> float:
    return float(text.replace(",", "."))


def lines(source, first: int, last: int):
    for n in range(first, last + 1):
        yield from source[n].splitlines()


def clean(value: float):
    return int(value) if value == int(value) else round(value, 4)


def short(value: float) -> str:
    return f"{value:g}"


# --- areas (mm2), to check every row against the published mass -----------------------------------------------------------------------------


def area(shape: str, d: dict) -> float:
    k = 1 - math.pi / 4
    if shape == "tube_rect":
        h, b, t, ro, ri = (d[x] for x in ("h", "b", "t", "ro", "ri"))
        return h * b - 4 * k * ro**2 - ((h - 2 * t) * (b - 2 * t) - 4 * k * ri**2)
    if shape == "tube_round":
        return math.pi / 4 * (d["d"] ** 2 - (d["d"] - 2 * d["t"]) ** 2)
    if shape == "angle":
        return d["t"] * (d["h"] + d["b"] - d["t"]) + k * (d["r1"] ** 2 - 2 * d["r2"] ** 2)
    if shape == "beam":
        return 2 * d["b"] * d["tf"] + (d["h"] - 2 * d["tf"]) * d["tw"] + 4 * k * d["r"] ** 2
    if shape == "channel":
        h, b, tw, tf, r1, r2, s = (d[x] for x in ("h", "b", "tw", "tf", "r1", "r2", "slope"))
        lean = math.atan(s)
        turn = math.pi / 2 - lean  # the angle each radius turns through, at the web and at the toe alike
        flat = h * tw + 2 * (b - tw) * (tf - s * tw / 2)
        return flat + 2 * (r1**2 - r2**2) * (math.tan(turn / 2) - turn / 2)
    if shape == "bar_round":
        return math.pi / 4 * d["d"] ** 2
    return d["h"] * d["b"]


# --- ArcelorMittal: I sections and channels -------------------------------------------------------------------------------------------------


def am_numbers(rest: str) -> list[float]:
    """The numbers at the start of a row, without the footnote marks."""
    out = []
    for token in rest.replace(")", " ").split():
        if not re.fullmatch(r"\d+(,\d+)?", token):
            break
        out.append(num(token))
    return out


def am_rows(first, last, pattern):
    for line in lines(AM, first, last):
        m = re.match(rf"\s*({pattern})\s*[#^*]?\s+(.*)$", line)
        if m:
            yield m.group(1), am_numbers(m.group(2))


clear_height: dict[str, tuple[float, float]] = {}  # name -> (hi, d)


def am_webbed(first, last, pattern):
    """G h b tw tf r hi: the offset (a footnote's number may come first) is the one where hi = h - 2 tf."""
    for name, n in am_rows(first, last, pattern):
        for o in (0, 1):
            if len(n) >= o + 7 and abs(n[o + 1] - 2 * n[o + 4] - n[o + 6]) <= 1.01:
                if len(n) >= o + 8:
                    clear_height[name] = (n[o + 6], n[o + 7])
                yield name, dict(zip(("h", "b", "tw", "tf", "r"), n[o + 1 : o + 6])), n[o]
                break


def beam_dims(d):
    return {**d, "slope": 0}


def channel_dims(d):
    return {"h": d["h"], "b": d["b"], "tw": d["tw"], "tf": d["tf"], "r1": d["r"], "r2": 0, "slope": 0}


def mass_name(prefix: str, text: str) -> str:
    return f"{prefix} " + re.sub(r"\s*x\s*", "x", text)


ipe = [(n, beam_dims(d), g) for n, d, g in am_webbed(48, 53, r"IPE (?:750 x \d+|\d+)")]
he = list(am_webbed(54, 61, r"HE \d+ [AB](?=\s)"))
hea = [(f"HEA {n.split()[1]}", beam_dims(d), g) for n, d, g in he if n.split()[2] == "A"]
heb = [(f"HEB {n.split()[1]}", beam_dims(d), g) for n, d, g in he if n.split()[2] == "B"]
ub = [(mass_name("UB", n[3:]), beam_dims(d), g) for n, d, g in am_webbed(74, 87, r"UB \d+ x \d+ x \d+")]
uc = [(mass_name("UC", n[3:]), beam_dims(d), g) for n, d, g in am_webbed(88, 91, r"UC \d+ x \d+ x \d+")]
upe = [(n, channel_dims(d), g) for n, d, g in am_webbed(96, 97, r"UPE \d+")]
pfc = [(mass_name("PFC", n[4:]), channel_dims(d), g) for n, d, g in am_webbed(98, 99, r"PFC \d+ x \d+ x \d+")]

# Taper flange channels: G h b tw tf r1 r2. The sheet gives the slope as 8 % up to h = 300 with tf at b/2 from the toe, and 5 % above with tf at
# (b - tw)/2; here tf is always at b/2.
upn = []
for name, n in am_rows(100, 101, r"UPN \d+"):
    if len(n) < 8 or n[1] != num(name.split()[1]):
        continue
    g, h, b, tw, tf, r1, r2 = n[:7]
    slope = 0.08 if h <= 300 else 0.05
    if h > 300:
        tf = round(tf + slope * tw / 2, 3)
    upn.append((name, {"h": h, "b": b, "tw": tw, "tf": tf, "r1": r1, "r2": r2, "slope": slope}, g))

# --- ArcelorMittal: angles and bars ---------------------------------------------------------------------------------------------------------

equal, unequal = [], []
SIZE = r"(\d+(?:,\d)?)"
# Equal legs: page 102 gives G h t r1 r2 r3 (r3, the heel, is not drawn); the pages after it give G h t r1, and the catalogue says their
# properties "have been calculated with r2 = 1/2 . r1". Unequal legs give G h b t r1 r2.
for page in range(102, 112):
    for line in lines(AM, page, page):
        m = re.match(rf"\s*L {SIZE} x {SIZE} x {SIZE}\s*[#^*]?\s+(.*)$", line)
        if not m:
            continue
        a, b, t = (num(m.group(i)) for i in (1, 2, 3))
        n = am_numbers(m.group(4))
        for o in (0, 1):
            if a == b and len(n) >= o + 5 and n[o + 1] == a and n[o + 2] == t:
                r1 = n[o + 3]
                r2 = n[o + 4] if page == 102 else min(r1 / 2, t)
                if r2 < r1 / 2 and page != 102:
                    log.append(f"angle_equal: L {short(a)}x{short(b)}x{short(t)} toe radius {r1 / 2:g} is more than the leg is thick; {t:g} is taken")
                if page in (102, 104, 106, 108):  # the pages that follow them list section properties
                    equal.append((f"L {short(a)}x{short(b)}x{short(t)}", {"h": a, "b": b, "t": t, "r1": r1, "r2": r2}, n[o]))
                break
            if a != b and len(n) >= o + 6 and n[o + 1] == a and n[o + 2] == b and n[o + 3] == t:
                unequal.append((f"L {short(a)}x{short(b)}x{short(t)}", {"h": a, "b": b, "t": t, "r1": n[o + 4], "r2": n[o + 5]}, n[o]))
                break

am_square = []
for line in lines(AM, 112, 112):
    m = re.match(r"\s*(\d+) x (\d+)\s+(\d+,\d+)\s", line)  # the first mass column: sharp corners only
    if m and m.group(1) == m.group(2):
        am_square.append((f"Square {m.group(1)}", {"h": num(m.group(1)), "b": num(m.group(1))}, num(m.group(3))))
am_round = []
for line in lines(AM, 113, 113):
    m = re.match(r"\s*R (\d+(?:,\d+)?)\s+(\d+,\d+)\s+(\d+(?:,\d+)?)\s", line)
    if m:
        am_round.append((f"Round {short(num(m.group(1)))}", {"d": num(m.group(1))}, num(m.group(2))))

# --- the stock guide ------------------------------------------------------------------------------------------------------------------------

stock_beams = {}  # "457x191x67" -> (dims, kg/m)
for line in lines(STOCK, 2, 5):
    m = re.match(r"\s*(\d+ x \d+ x \d+)\s+(\d+\.\d+)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+\.\d+)\s+(\d+\.\d+)\s*$", line)
    if m:
        key = m.group(1).replace(" ", "")
        stock_beams[key] = num(m.group(2))

stock_angles = {}  # (h, b, t) -> kg/m
for line in lines(STOCK, 6, 8):
    line = re.sub(r"(?<![a-zA-Z])l(?=\d)", "1", line)  # the guide prints a letter l for some 1s
    m = re.match(r"\s*(\d+)\s*x\s*(\d+)\s*x\s*(\d+)\s+(\d+\.\d+)", line)
    if m:
        stock_angles[(num(m.group(1)), num(m.group(2)), num(m.group(3)))] = num(m.group(4))

stock_round, stock_square = {}, {}
section = None
for line in lines(STOCK, 9, 9):
    if line.strip() in ("ROUNDS", "SQUARES"):
        section = line.strip()
    pairs = re.findall(r"(?<![\d.])(\d+(?:\.\d+)?)\s+(\d+\.\d{3})(?!\d)", line)
    for size, kg in pairs:
        (stock_square if section == "SQUARES" else stock_round)[num(size)] = num(kg)

stock_flats = {}
for line in lines(STOCK, 10, 13):
    for w, t, kg in re.findall(r"(\d+) x (\d+)\*?\s+(\d+\.\d+)", line):
        stock_flats[(num(w), num(t))] = num(kg)

stock_hollow = []  # (dims tuple, kg/m); a row "x 2.5" repeats the size above it
size = None
for line in lines(STOCK, 21, 28):
    m = re.match(r"\s*(?:(\d+(?:\.\d+)?(?: x \d+)?) )?\s*x\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s", line)
    if m:
        if m.group(1):
            size = tuple(num(v) for v in m.group(1).split(" x "))
        if size:
            stock_hollow.append((size + (num(m.group(2)),), num(m.group(3))))

gauge = {}
for line in lines(STOCK, 33, 33):
    m = re.match(r"\s*(\d+)\s+(0\.\d+)\s+(\d+\.\d+)\s*$", line)
    if m:
        gauge[int(m.group(1))] = num(m.group(3))

# --- the Blue Book --------------------------------------------------------------------------------------------------------------------------


def blue_numbers(text: str) -> list[float]:
    return [num(t) for t in text.split() if re.fullmatch(r"\d+(\.\d+)?", t)]


def blue_radii(hot: bool, t: float):
    """Page "3.3.1" of the Blue Book: EN 10210-2 1.5t outside and 1.0t inside; EN 10219-2 2t / 2.5t / 3t outside, 1t / 1.5t / 2t inside."""
    if hot:
        return 1.5 * t, t
    k = 2.0 if t <= 6 else 2.5 if t <= 10 else 3.0
    return k * t, (k - 1) * t


def blue_rect(first, last, hot: bool, columns: int):
    out, size = [], None
    for line in lines(BLUE, first, last):
        m = re.match(r"\s*(?:(\d+(?:\.\d+)?)\s*x\s*(\d+(?:\.\d+)?))?\s+(\d.*)$", line)
        if not m:
            continue
        n = blue_numbers(m.group(3))
        if len(n) != columns:
            continue
        if m.group(1):
            size = (num(m.group(1)), num(m.group(2)))
        h, b = size
        t, kg, printed_area = n[0], n[1], n[2] * 100
        ro, ri = blue_radii(hot, t)
        dims = {"h": h, "b": b, "t": t, "ro": ro, "ri": ri}
        if abs(area("tube_rect", dims) - printed_area) > max(0.012 * printed_area, 6):
            log.append(f"Blue Book area differs: {'hot' if hot else 'cold'} {short(h)}x{short(b)}x{short(t)}: {area('tube_rect', dims):.0f} / {printed_area:.0f}")
        out.append((f"{'SHS' if columns == 12 else 'RHS'} {short(h)}x{short(b)}x{short(t)}", dims, kg))
    return out


def blue_round(first, last):
    out, d = [], None
    for line in lines(BLUE, first, last):
        if not re.match(r"\s*\d", line):
            continue
        n = blue_numbers(line)
        if len(n) == 13:
            d, n = n[0], n[1:]
        elif len(n) != 12:
            continue
        t, kg = n[0], n[1]
        out.append((f"CHS {short(d)}x{short(t)}", {"d": d, "t": t}, kg))
    return out


shs_hot, rhs_hot, chs_hot = blue_rect(84, 87, True, 12), blue_rect(88, 94, True, 17), blue_round(80, 83)
chs_cold, shs_cold, rhs_cold = blue_round(96, 98), blue_rect(99, 101, False, 12), blue_rect(102, 105, False, 17)

blue_beams = {}
for first, last, prefix in ((68, 73, "UB"), (74, 75, "UC")):
    for line in lines(BLUE, first, last):
        m = re.match(r"\s*(\d+x\d+x\d+)\s*\+?\s+(\d.*)$", line)
        if m:
            n = blue_numbers(m.group(2))
            if len(n) >= 7 and abs(n[1] - 2 * n[4] - 2 * n[5] - n[6]) <= 0.2:  # d = h - 2 tf - 2 r: not a row of properties
                blue_beams[f"{prefix} {m.group(1)}"] = (dict(zip(("h", "b", "tw", "tf", "r"), n[1:6])), n[0])
blue_pfc = {}
for line in lines(BLUE, 108, 108):
    m = re.match(r"\s*(\d+x\d+x\d+)\s+(\d.*)$", line)
    if m:
        n = blue_numbers(m.group(2))
        blue_pfc[f"PFC {m.group(1)}"] = (dict(zip(("h", "b", "tw", "tf", "r"), n[1:6])), n[0])
blue_angles = {}
for line in lines(BLUE, 113, 115):
    m = re.match(r"\s*(\d+)x(\d+)\s+(\d+)\s*\+?\s+(\d.*)$", line)
    if m:
        n = blue_numbers(m.group(4))
        a, b, t = (num(m.group(i)) for i in (1, 2, 3))
        dims = {"h": a, "b": b, "t": t, "r1": n[1], "r2": n[2]}
        if n[1] <= n[2] or abs(area("angle", dims) * 7.85 / 1000 - n[0]) > 0.015 * n[0]:  # a row of properties
            continue
        blue_angles[(num(m.group(1)), num(m.group(2)), num(m.group(3)))] = (n[0], n[1], n[2])  # kg/m, r1, r2

# --- British Steel and Montanstahl ----------------------------------------------------------------------------------------------------------

bs = {}
for source in (BS_IPE, BS_HE):
    for n_page in range(1, len(source)):
        for line in source[n_page].splitlines():
            m = re.match(r"\s*(IPE \d+(?: x \d+)?|HE \d+ [AB])\s+\d+ x \d+ x [\d.]+\s+(\d.*)$", line)
            if m:
                n = blue_numbers(m.group(2))
                name = m.group(1)
                if name.startswith("HE "):
                    name = f"HE{name.split()[2]} {name.split()[1]}"
                bs[name] = (dict(zip(("h", "b", "tw", "tf", "r"), n[1:6])), n[0])

mont = []
for line in lines(MONT, 1, len(MONT) - 1):
    m = re.match(r"\s*(UPE \d+)\s+(\d.*)$", line)
    if m:
        kg, h, b, tw, tf, _, hi, d = blue_numbers(m.group(2))[:8]
        mont.append((m.group(1), {"h": h, "b": b, "tw": tw, "tf": tf, "r1": (hi - d) / 2, "r2": 0, "slope": 0}, kg))

# --- Aalco ----------------------------------------------------------------------------------------------------------------------------------

AL82, AL63 = "seed-aluminum-6082-t6", "seed-aluminum-6063-t6"
SS304, SS316 = "seed-stainless-steel-304l-1-4307", "seed-stainless-steel-316l-1-4404"
S304, S316 = "seed-stainless-steel-304", "seed-stainless-steel-316"

# (page, left edge of the table, top of its "Size" heading) -> (family, the materials that table is for). Read off the page images.
TABLES = {
    (4, 813, 79): ("alu_round_bar", [AL82]),
    (4, 996, 79): ("alu_flat", [AL82]),
    (5, 35, 79): ("alu_flat", [AL82]),
    (5, 218, 78): ("alu_flat", [AL82]),
    (5, 218, 365): ("alu_flat", [AL63]),
    (5, 218, 561): ("alu_square_bar", [AL82]),
    (5, 400, 78): ("alu_channel", [AL63]),
    (5, 400, 416): ("alu_channel", [AL82]),
    (5, 631, 80): ("alu_angle", [AL82]),
    (5, 631, 419): ("alu_angle", [AL63]),
    (5, 813, 79): ("alu_angle", [AL63]),
    (5, 813, 369): ("alu_angle", [AL82]),
    (6, 35, 79): ("alu_tube_round", [AL82]),
    (6, 218, 79): ("alu_tube_round", [AL63]),
    (6, 218, 464): ("alu_tube_round", [AL82]),
    (6, 400, 78): ("alu_shs", [AL82]),
    (6, 401, 263): ("alu_shs", [AL82]),
    (6, 400, 370): ("alu_shs", [AL63]),
    (6, 400, 538): ("alu_rhs", [AL63]),
    (9, 997, 79): ("ss_square_bar", [SS304]),
    (9, 997, 203): ("ss_square_bar", [SS316]),
    (9, 814, 524): ("ss_angle", [SS304, SS316]),
    (10, 218, 78): ("ss_round_bar", [SS304, SS316]),
    (10, 400, 79): ("ss_round_bar", [SS304, SS316]),
    (10, 631, 79): ("ss_flat", [SS304, SS316]),
    (10, 813, 79): ("ss_flat", [SS304]),
    (10, 813, 398): ("ss_flat", [SS316]),
    (10, 995, 79): ("ss_flat", [SS304]),
    (11, 36, 79): ("ss_tube_round", [S304, S316]),
    (11, 218, 79): ("ss_tube_round", [S304, S316]),
    (11, 400, 96): ("ss_tube_round", [S304, S316]),
    (11, 400, 186): ("ss_tube_round", [S304, S316]),
    (11, 631, 79): ("ss_tube_round", [S304, S316]),
    (11, 631, 249): ("ss_tube_round", [S304]),
    (12, 631, 78): ("ss_shs", [S304]),
    (12, 631, 329): ("ss_shs", [S304]),
    (12, 631, 492): ("ss_shs", [S316]),
    (12, 631, 761): ("ss_shs", [S304]),
    (12, 813, 400): ("ss_shs", [S304]),
    (12, 996, 78): ("ss_shs", [S304]),
    (12, 997, 364): ("ss_shs", [S316]),
    (13, 36, 79): ("ss_rhs", [S304]),
    (13, 36, 442): ("ss_rhs", [S304]),
    (13, 218, 79): ("ss_rhs", [S316]),
    (13, 218, 280): ("ss_rhs", [S304]),
    (13, 218, 688): ("ss_rhs", [S316]),
}


def glyphs(word) -> str:
    """The word with mixed numbers spelled "1+1/4". The list sets a fraction's figures narrower than a whole number's, or as one glyph."""
    out, previous = "", None
    for c in word["chars"]:
        text = c["text"].replace("⁄", "/")
        small = text.isdigit() and (c["x1"] - c["x0"]) / c["size"] < 0.42
        one_glyph = len(text) > 1 and "/" in text
        if (one_glyph and previous in ("whole", "small")) or (small and previous == "whole"):
            out += "+"
        out += text
        previous = "whole" if text.isdigit() and not small else "small" if small else None
    return re.sub(r"(?<![+\d])(\d+)/(\d+)", mixed, out)


def mixed(match) -> str:
    """A "fraction" of one or more is a mixed number set without its space: "13/4" reads 1 3/4."""
    top, bottom = match.group(1), int(match.group(2))
    for split in (1, 2):
        if int(top) >= bottom and top[:-split] and int(top[-split:]) < bottom:
            return f"{top[:-split]}+{top[-split:]}/{bottom}"
    return match.group(0)


def aalco_tables():
    found = {}
    with pdfplumber.open(pdf("aalco-stocklist")) as doc:
        for n in sorted({key[0] for key in TABLES}):
            page = doc.pages[n - 1]
            words = page.extract_words(keep_blank_chars=True, x_tolerance=1.5, return_chars=True, extra_attrs=["size"])
            heads = []
            for w in words:
                if w["text"].strip() == "Size":
                    kg = [k for k in words if "KG/M" in k["text"].upper() and abs(k["top"] - w["top"]) < 4 and k["x0"] > w["x0"]]
                    if kg:
                        heads.append((w["x0"], min(kg, key=lambda k: k["x0"])["x1"], w["top"]))
            for x0, x1, top in heads:
                key = next((k for k in TABLES if k[0] == n and abs(k[1] - x0) <= 2 and abs(k[2] - top) <= 2), None)
                if key is None:
                    continue
                below = [t for a, b, t in heads if t > top + 5 and a < x1 and b > x0]
                stop = min(below) if below else page.height - 40
                rows = {}
                for w in words:
                    if x0 - 3 <= w["x0"] and w["x1"] <= x1 + 3 and top + 5 < w["top"] < stop:
                        rows.setdefault(round(w["top"] / 3), []).append(w)
                found[key] = [" ".join(glyphs(w) for w in sorted(rows[r], key=lambda w: w["x0"])).strip() for r in sorted(rows)]
    missing = set(TABLES) - set(found)
    assert not missing, missing
    return found


NUMBER = r"(\d+\+\d+/\d+|\d+/\d+|\d+(?:\.\d+)?)"


def value(text: str) -> float:
    whole, _, rest = text.rpartition("+")
    total = float(whole) if whole else 0.0
    a, _, b = rest.partition("/")
    return total + float(a) / float(b) if b else total + float(a)


def written(text: str) -> str:
    """A size as the list writes it, tidied: "1+1/4" reads 1 1/4."""
    text = re.sub(r"\s*\(.*?\)", "", text)
    text = re.sub(r"\b(SATIN|304|316)$", "", text.strip()).strip()
    text = text.replace("”", '"').replace("+", " ")
    text = re.sub(r"\b(DIA|SQUARE|SQ\.?|O/D|OD)(?![A-Za-z])", "", text)
    text = re.sub(r"(?i)(\d)mm", r"\1", text)
    text = re.sub(r"(\d)SWG", r"\1 SWG", text)
    return " ".join(re.sub(r"\s*[Xx]\s*", " x ", text).split())


def measures(size: str) -> list[float]:
    """Every length in a size, in mm."""
    size = re.sub(r"\(.*?\)", "", size).replace("”", '"')
    size = re.sub(r"\b(SATIN|304|316)$", "", size.strip())
    out = []
    inches = '"' in size and "mm" not in size.lower()  # one row drops the mark after its last figure
    for text, unit in re.findall(NUMBER + r"\s*(SWG|swg|mm|MM|\")?", size):
        v = value(text)
        out.append(gauge[int(v)] if unit.upper() == "SWG" else v * 25.4 if unit == '"' or (inches and not unit) else v)
    return out


PREFIX = {
    "flat": "Flat", "round_bar": "Round", "square_bar": "Square", "angle": "L", "channel": "Channel", "tube_round": "Tube", "shs": "SHS", "rhs": "RHS",
}
SHAPES = {
    "flat": "bar_rect", "round_bar": "bar_round", "square_bar": "bar_rect", "angle": "angle", "channel": "channel", "tube_round": "tube_round",
    "shs": "tube_rect", "rhs": "tube_rect",
}


def aalco_dims(kind: str, m: list[float]) -> dict:
    """A stock list gives a size and a mass only: corners are sharp."""
    if kind == "flat":
        return {"h": min(m), "b": max(m)}  # it lies flat: the height is the thickness
    if kind == "round_bar":
        return {"d": m[0]}
    if kind == "square_bar":
        return {"h": m[0], "b": m[0]}
    if kind == "tube_round":
        return {"d": m[0], "t": m[1]}
    if kind == "angle":
        assert len(m) == 3 or m[2] == m[3], m
        return {"h": m[0], "b": m[1], "t": m[2], "r1": 0, "r2": 0}
    if kind == "channel":
        return {"h": m[0], "b": m[1], "tw": m[2], "tf": m[3], "r1": 0, "r2": 0, "slope": 0}
    if kind == "shs":
        h, b, t = (m[0], m[0], m[1]) if len(m) == 2 else m
    else:
        h, b, t = m
    return {"h": h, "b": b, "t": t, "ro": 0, "ri": 0}


aalco: dict[str, dict] = {}  # family -> name -> [dims, kg/m, materials]
for key, rows in sorted(aalco_tables().items()):
    family, materials = TABLES[key]
    kind = family.split("_", 1)[1]
    for row in rows:
        m = re.match(r"(.*?)\s+(\d+(?:\.\d+)?)$", row)
        if not m or not re.match(r"\s*\d", m.group(1)):
            continue
        size, kg = m.group(1), float(m.group(2))
        try:
            dims = aalco_dims(kind, measures(size))
        except (IndexError, ValueError, AssertionError, KeyError) as error:
            log.append(f"{family}: cannot read '{row}' ({error!r})")
            continue
        dims = {k: clean(round(v, 3)) for k, v in dims.items()}
        name = f"{PREFIX[kind]} {written(size)}"
        known = aalco.setdefault(family, {})
        twin = next((n for n, (d, _, _) in known.items() if d == dims), None)
        if twin:
            if abs(known[twin][1] - kg) > max(0.02 * kg, 0.011):
                log.append(f"{family}: {name} listed at {known[twin][1]} and {kg} kg/m")
            known[twin][2] = sorted(set(known[twin][2]) | set(materials))
        else:
            known[name] = [dims, kg, list(materials)]

# --- the families ---------------------------------------------------------------------------------------------------------------------------

DENSITY = {"steel": [7.85], "alu": [2.70], "ss": [7.90, 7.96, 8.00]}  # g/cm3, to check the published masses


def fits(shape: str, dims: dict, kg: float, density) -> bool:
    """Within 1 %, or within half the last figure the source prints, for any of the densities."""
    half = 0.5 * 10 ** -len(repr(float(kg)).split(".")[1]) if kg < 10 else 0
    return any(abs(area(shape, dims) * rho / 1000 - kg) <= max(0.01 * kg, half + 1e-9) for rho in (density if isinstance(density, list) else [density]))


def write(family, name, standard, edition, sources, shape, materials, sizes, density):
    seen, out = {}, []
    for size_name, dims, kg, common in sizes:
        dims = {k: clean(v) for k, v in dims.items()}
        if size_name in seen:
            if seen[size_name] != dims:
                log.append(f"{family}: {size_name} twice with different dimensions")
            continue
        seen[size_name] = dims
        if not fits(shape, dims, kg, density):
            off = area(shape, dims) * (density[0] if isinstance(density, list) else density) / 1000
            log.append(f"{family}: OFF {size_name}: {off:.3f} calculated, {kg} published ({(off / kg - 1) * 100:+.1f} %)")
        out.append({"name": size_name, "dims": dims, "kg_m": kg, "common": common})
    order = ("b", "h") if shape == "bar_rect" else ("h", "d", "b", "t", "tw", "tf")
    out.sort(key=lambda s: ([s["dims"].get(k, 0) for k in order], s["kg_m"]))
    head = {"id": family, "name": name, "region": "Europe", "standard": standard, "edition": edition, "sources": sources, "shape": shape, "materials": materials}
    body = ",\n".join("    " + json.dumps(size, ensure_ascii=False) for size in out)
    text = json.dumps(head, indent=2, ensure_ascii=False)[:-2] + ',\n  "sizes": [\n' + body + "\n  ]\n}\n"
    (OUT / f"{family}.json").write_text(text, encoding="utf-8")
    log.append(f"{family}: {len(out)} sizes, {sum(s['common'] for s in out)} common")


def compare(family, ours: dict, theirs: dict, keys):
    """Where two publishers give the same size."""
    both = sorted(set(ours) & set(theirs))
    differ = [f"{n} {k} {ours[n][0][k]:g}/{theirs[n][0][k]:g}" for n in both for k in keys if abs(ours[n][0][k] - theirs[n][0][k]) > 0.11]
    differ += [f"{n} kg/m {ours[n][1]:g}/{theirs[n][1]:g}" for n in both if abs(ours[n][1] - theirs[n][1]) > 0.011 * ours[n][1]]
    log.append(f"{family}: {len(both)} of {len(ours)} sizes also in the second source, {len(differ)} differences: {differ[:12]}")


def table(rows):
    return {name: (dims, kg) for name, dims, kg in rows}


STEEL_OPEN = ["seed-s235jr-steel", "seed-s275jr-steel", "seed-s355j2-steel"]
STEEL_UK = ["seed-s275jr-steel", "seed-s355j2-steel"]
TUBE = ["seed-s235jrh-steel", "seed-s275j2h-steel", "seed-s355j2h-steel"]
steel = DENSITY["steel"][0]


def in_stock(name: str) -> bool:
    return name.split(" ", 1)[1] in stock_beams


compare("ipe", table(ipe), {n: v for n, v in bs.items() if n.startswith("IPE")}, ("h", "b", "tw", "tf", "r"))
compare("hea", table(hea), {n: v for n, v in bs.items() if n.startswith("HEA")}, ("h", "b", "tw", "tf", "r"))
compare("heb", table(heb), {n: v for n, v in bs.items() if n.startswith("HEB")}, ("h", "b", "tw", "tf", "r"))
for family, name, rows, sources in (
    ("ipe", "IPE beam", ipe, [SRC_AM, SRC_BS_IPE]),
    ("hea", "HEA beam", hea, [SRC_AM, SRC_BS_HE]),
    ("heb", "HEB beam", heb, [SRC_AM, SRC_BS_HE]),
):
    write(family, name, "EN 10365", "2017", sources, "beam", STEEL_OPEN, [(n, d, g, False) for n, d, g in rows], steel)


def universal(family: str, rows: list) -> list:
    """The Blue Book's rows (BS 4-1), then the ArcelorMittal sizes it lacks. Where an ArcelorMittal row's own radius misses its mass and the radius
    its h_i and d columns give does not, the latter is taken."""
    theirs = {n: v for n, v in blue_beams.items() if n.startswith(family.upper())}
    compare(family, table(rows), theirs, ("h", "b", "tw", "tf", "r"))
    out = [(n, beam_dims(d), kg) for n, (d, kg) in theirs.items()]
    for name, dims, kg in rows:
        same = [n for n, (d, _) in theirs.items() if abs(d["h"] - dims["h"]) < 1 and abs(d["b"] - dims["b"]) < 1
                and abs(d["tw"] - dims["tw"]) < 0.35 and abs(d["tf"] - dims["tf"]) < 0.35]
        if name in theirs or same:
            continue
        nominal = num(name.split("x")[-1])
        if abs(kg - nominal) > 0.02 * nominal:
            log.append(f"{family}: left out {name}: its mass column reads {kg}")
            continue
        source_name = next(n for n in clear_height if mass_name(family.upper(), n[3:]) == name)
        hi, d = clear_height[source_name]
        if not fits("beam", dims, kg, steel) and fits("beam", {**dims, "r": (hi - d) / 2}, kg, steel):
            log.append(f"{family}: {name} radius {dims['r']:g} in the sheet, {(hi - d) / 2:g} from its d column, which is taken")
            dims = {**dims, "r": (hi - d) / 2}
        out.append((name, dims, kg))
    return out


for family, name, rows in (("ub", "UB universal beam", ub), ("uc", "UC universal column", uc)):
    write(family, name, "BS 4-1 and EN 10365", "2005 and 2017", [SRC_BLUE, SRC_AM, SRC_STOCK], "beam", STEEL_UK,
          [(n, d, g, in_stock(n)) for n, d, g in universal(family, rows)], steel)
compare("pfc", table(pfc), blue_pfc | {}, ("h", "b", "tw", "tf"))
only_blue = [(n, channel_dims(d), kg) for n, (d, kg) in blue_pfc.items() if n not in table(pfc)]
log.append(f"pfc: only in the Blue Book: {[n for n, _, _ in only_blue]}")
write("pfc", "PFC parallel flange channel", "EN 10365", "2017", [SRC_AM, SRC_BLUE, SRC_STOCK], "channel", STEEL_UK,
      [(n, d, g, in_stock(n)) for n, d, g in pfc + only_blue], steel)
write("upe", "UPE parallel flange channel", "EN 10365", "2017", [SRC_AM], "channel", STEEL_OPEN, [(n, d, g, False) for n, d, g in upe], steel)
write("upn", "UPN taper flange channel", "EN 10365", "2017", [SRC_AM], "channel", STEEL_OPEN, [(n, d, g, False) for n, d, g in upn], steel)

for family, name, rows, equal_legs in (("angle_equal", "Equal angle", equal, True), ("angle_unequal", "Unequal angle", unequal, False)):
    both = [(n, d) for n, d, _ in rows if (d["h"], d["b"], d["t"]) in blue_angles]
    differ = [f"{n} r {d['r1']:g},{d['r2']:g} / {blue_angles[(d['h'], d['b'], d['t'])][1:]}" for n, d in both
              if (d["r1"], d["r2"]) != blue_angles[(d["h"], d["b"], d["t"])][1:]]
    ours = {(d["h"], d["b"], d["t"]) for _, d, _ in rows}
    missing = [k for k in blue_angles if (k[0] == k[1]) == equal_legs and k not in ours]
    log.append(f"{family}: {len(both)} of {len(rows)} also in the Blue Book, radii differ: {differ[:8]}; Blue Book only: {missing}")
    mass = [f"{n} {kg:g}/{blue_angles[(d['h'], d['b'], d['t'])][0]:g}" for n, d, kg in rows
            if (d["h"], d["b"], d["t"]) in blue_angles and abs(kg - blue_angles[(d["h"], d["b"], d["t"])][0]) > 0.011 * kg]
    log.append(f"{family}: kg/m differs from the Blue Book: {mass}")
    have = ours | set(missing)
    log.append(f"{family}: stock guide sizes not in the table: {[k for k in stock_angles if (k[0] == k[1]) == equal_legs and k not in have]}")
    only_blue = [(f"L {short(a)}x{short(b)}x{short(t)}", {"h": a, "b": b, "t": t, "r1": blue_angles[(a, b, t)][1], "r2": blue_angles[(a, b, t)][2]},
                  blue_angles[(a, b, t)][0]) for a, b, t in missing]
    write(family, name, "EN 10056-1", "2017", [SRC_AM, SRC_BLUE, SRC_STOCK], "angle", STEEL_OPEN,
          [(n, d, g, (d["h"], d["b"], d["t"]) in stock_angles) for n, d, g in rows + only_blue], steel)

flats = [(f"Flat {short(w)}x{short(t)}", {"h": min(w, t), "b": max(w, t)}, kg, True) for (w, t), kg in stock_flats.items()]
write("flat", "Flat bar", "EN 10058", "as stocked", [SRC_STOCK], "bar_rect", STEEL_OPEN, flats, steel)
rounds = {n: (d, kg) for n, d, kg in am_round}
rounds.update({f"Round {short(d)}": ({"d": d}, kg) for d, kg in stock_round.items()})
write("round_bar", "Round bar", "EN 10060", "2003", [SRC_AM, SRC_STOCK], "bar_round", STEEL_OPEN,
      [(n, d, kg, d["d"] in stock_round) for n, (d, kg) in rounds.items()], steel)
squares = {n: (d, kg) for n, d, kg in am_square}
squares.update({f"Square {short(a)}": ({"h": a, "b": a}, kg) for a, kg in stock_square.items()})
write("square_bar", "Square bar", "EN 10059", "2003", [SRC_AM, SRC_STOCK], "bar_rect", STEEL_OPEN,
      [(n, d, kg, d["h"] in stock_square) for n, (d, kg) in squares.items()], steel)


def hollow_in_stock(shape: str, dims: dict) -> bool:
    """The guide does not say hot finished or cold formed, so a size it lists is common in both."""
    key = (dims["d"], dims["t"]) if shape == "tube_round" else (dims["h"], dims["b"], dims["t"])
    return key in listed


listed = {s for s, _ in stock_hollow}
for family, name, standard, edition, rows, shape in (
    ("shs_hot", "Square tube, hot finished", "EN 10210-2", "2006", shs_hot, "tube_rect"),
    ("rhs_hot", "Rectangular tube, hot finished", "EN 10210-2", "2006", rhs_hot, "tube_rect"),
    ("chs_hot", "Round tube, hot finished", "EN 10210-2", "2006", chs_hot, "tube_round"),
    ("shs_cold", "Square tube, cold formed", "EN 10219-2", "2006", shs_cold, "tube_rect"),
    ("rhs_cold", "Rectangular tube, cold formed", "EN 10219-2", "2006", rhs_cold, "tube_rect"),
    ("chs_cold", "Round tube, cold formed", "EN 10219-2", "2006", chs_cold, "tube_round"),
):
    write(family, name, standard, edition, [SRC_BLUE, SRC_STOCK], shape, TUBE,
          [(n, d, kg, hollow_in_stock(shape, d)) for n, d, kg in rows], steel)
have = {(d["d"], d["t"]) for _, d, _ in chs_hot + chs_cold} | {(d["h"], d["b"], d["t"]) for _, d, _ in shs_hot + shs_cold + rhs_hot + rhs_cold}
log.append(f"stock guide hollow sizes in no Blue Book table: {sorted(listed - have)}")

write("ss_upe", "UPE channel, stainless laser welded", "EN 10365", "2017", [SRC_MONT], "channel", [SS304, SS316],
      [(n, d, kg, False) for n, d, kg in mont], DENSITY["ss"])

NAMES = {
    "flat": "flat bar", "round_bar": "round bar", "square_bar": "square bar", "angle": "angle", "channel": "channel", "tube_round": "round tube",
    "shs": "square tube", "rhs": "rectangular tube",
}
for family, sizes in aalco.items():
    metal, kind = family.split("_", 1)
    name = f"{'Aluminium' if metal == 'alu' else 'Stainless'} {NAMES[kind]}"
    materials = sorted({m for _, _, ms in sizes.values() for m in ms}, key=[AL82, AL63, SS304, SS316, S304, S316].index)
    write(family, name, "Stockist's sizes", "2026", [SRC_AALCO], SHAPES[kind], materials,
          [(n, d, kg, True) for n, (d, kg, _) in sizes.items()], DENSITY[metal])

for metal, prefix in (("alu", "alu_"), ("ss", "ss_")):
    solid = [kg / area(SHAPES[f.split('_', 1)[1]], d) * 1000 for f, sizes in aalco.items() if f.startswith(prefix) and f.endswith(("flat", "_bar"))
             for d, kg, _ in sizes.values() if kg >= 1]
    solid.sort()
    log.append(f"{metal}: density from the list's bar masses: median {solid[len(solid) // 2]:.3f} g/cm3 over {len(solid)} rows")

print("\n".join(log))
