#!/usr/bin/env python3
"""Pack an export_full_trace.lua trace into the small form full_test.html replays.

Usage: tools/pack_trace.py trace.json packed.json [--inputs]

Keeps the setup and the random draws whole. Each frame becomes one row:
  [state initial, draw_end, player x, y, active,
   (x, y, active) per ghost, (x, y, in_effect) per pill]
--inputs also keeps what the network saw: per frame, one digit per input, the
value times search_path_length (every input is a whole number of those steps).
"""
import json
import sys

t = json.load(open(sys.argv[1]))
rows = []
inputs = []
spl = t["meta"]["search_path_length"]
for f in t.pop("frames"):
    p = f["player"]
    row = [f["ghost_state"][0], f["draw_end"],
           round(p["x"], 4), round(p["y"], 4), int(p["is_active"])]
    for g in f["ghosts"]:
        row += [round(g["x"], 4), round(g["y"], 4), int(g["is_active"])]
    for q in f["pills"]:
        row += [round(q["x"], 4), round(q["y"], 4), int(q["in_effect"])]
    rows.append(row)
    if "--inputs" in sys.argv[3:]:
        steps = [round(v * spl) for v in p["inputs"]]
        assert all(0 <= s <= 9 and abs(v * spl - s) < 1e-9 for v, s in zip(p["inputs"], steps))
        inputs.append("".join(map(str, steps)))
t["rows"] = rows
if inputs:
    t["inputs"] = inputs
json.dump(t, open(sys.argv[2], "w"), separators=(",", ":"))
