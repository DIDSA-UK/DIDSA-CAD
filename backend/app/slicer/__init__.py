"""Slicing with OrcaSlicer (docs/slicer-scope.md; the API is agreed in docs/slicer-worker-briefs.md).

Orca is a separate program, started for one job at a time and closed again. It accepts a 400 C nozzle and drops a part that is off the
plate without a word, so every safety check is ours: `jobs.prepare` before it runs, `gcode_check` on the file it wrote.
"""
