# Section families

One JSON file for each family, `<id>.json`. **No number from memory, and none copied from another program's data file:** dimensions and kg/m come from a
standard's or a stockist's table, and each family names two sources.

**No family is here yet:** the session that built this could not open a table (brief B, `docs/fabrications-worker-briefs.md`).

A family has `id` (the file's name), `name`, `region`, `standard`, `edition`, `sources` (two or more), `shape`, `materials` (ids from `materials.py`) and
`sizes`. A size has `name`, `dims` (mm; which ones, per shape: `check.py`), `kg_m` as published, and `common` (stockists keep it).
