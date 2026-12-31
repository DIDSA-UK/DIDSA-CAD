# Section families

One JSON file for each family, `<id>.json`. **No number from memory, and none copied from another program's data file.** The files are written by
`tools/section_tables.py` from the publishers' own PDFs, which are not in the repository (only dimensions and masses are taken, with the source
named). To change a number, change the script or its source document and run it again.

A family has `id` (the file's name), `name`, `region`, `standard`, `edition`, `sources`, `shape`, `materials` (ids from `../materials.py`) and `sizes`.
A size has `name`, `dims` (mm; which ones, per shape: `../check.py`), `kg_m` as published, and `common` (a stockist lists it).

## Sources

| Short | Document |
|---|---|
| AM | ArcelorMittal Europe, *Sections and Merchant Bars* sales programme 2024-1 |
| BB | SCI P363, *Steel Building Design: Design Data* (Blue Book), reprinted March 2015 |
| BMS | bmsteel *Steel Stock Guide* (2021) |
| BS | British Steel, *European sections*: IPE (CEISD:ENG:082021) and HE (CEHSD:ENG:082021) datasheets |
| MONT | Montanstahl AG, *UPE channels*, stainless steel laser welded profiles |
| AALCO | Aalco *Stocklist*, issue 17 (July 2026) |

## Rules the script applies

- **Which publisher wins.** IPE, HEA, HEB, UPE, UPN, angles and bars: AM. UB and UC: BB (it follows BS 4-1, with radii to 0.1 mm), then the
  sizes only AM lists. Round, square and rectangular tube: BB, with BMS only saying which sizes are stocked.
- **Tube corners** are not in the tables; they are the ones BB states for its own properties: hot finished 1.5 t outside and 1.0 t inside, cold
  formed 2 t, 2.5 t (over 6 mm) or 3 t (over 10 mm) outside and one t less inside.
- **UPN** flanges slope 8 % up to h = 300 and 5 % above, and above 300 AM gives `tf` at (b - tw)/2 from the toe: it is moved to b/2.
- **Equal angles:** where AM prints only the root radius, the toe radius is half of it, as AM says it calculates them, but never more than the
  leg is thick, which would be no shape. The third radius of the
  250 and 300 mm angles (at the heel) is not drawn.
- **Aluminium and stainless sizes** come with a mass and no radii: their corners are sharp. Gauge sizes are converted with the wire gauge table in
  BMS; inch sizes at 25.4 mm.
- **A flat lies flat:** `h` is its thickness and `b` its width.
- **Alloys** are named for a whole family, not for each size: a size may be listed in only one of them (say 6063-T6 and not 6082-T6).
- **Stainless UPE** radius is (hi - d)/2 from the datasheet's two heights.
- **UB 533x312x165 and x196:** AM's `r` column disagrees with its own `d` column and mass; the radius is taken from `d`.
- **Left out:** UC 305x305x454 (AM's mass column reads 545, which its own name contradicts); tees (no table to hand); American sections (not wanted);
  hollow sizes BMS lists that no BB table has (no corner radius is stated for them); angle sizes only BMS lists (no radii).

## Densities the published masses are checked at

Steel 7.85 g/cm3 (BB states it). Aluminium 2.70, worked out from AALCO's bar masses. Stainless 304L 7.90, worked out from AALCO's square bar
masses; 304 and 316 keep the app's 8.00. 316L / 1.4404 is 8.00 too (AGST Stahlhandel's data sheet "DIN EN 10088-3 Grade AISI 316L / EN 1.4404");
AALCO's own 316L bar masses work out at 7.96, within the 1 % allowed here. A size whose published mass is more than 1 % (or half its last printed figure)
from its dimensions is listed, with the reason, in `backend/tests/data/section_mass_exceptions.json`.
