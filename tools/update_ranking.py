#!/usr/bin/env python3
"""
tools/update_ranking.py

Upserts a NEAT champion entry in web/extinction/champions/ranking.json.
Called by tools/train_skills.sh after each successful publish round.

Usage:
    python3 tools/update_ranking.py <ranking.json> <id> <display_name> \
        <fitness_strategy> <genome_path> <eval_fitness> <n_lives> \
        [cells_per_life] [avg_lifetime_s] [pills_per_life] [ghosts_per_life] \
        [max_stuck_s]

Optional positional args 8-12 are floats; pass "null" to leave unchanged.
Exits 0 on success, 1 on error.
Prints the resulting entry id on stdout.
"""

import json
import sys
import os
from datetime import datetime, timezone

def _opt_float(s):
    """Parse optional float arg; returns None for 'null', empty string or missing."""
    if s is None or s in ("null", ""):
        return None
    return float(s)

def main():
    if len(sys.argv) < 8:
        print(f"usage: {sys.argv[0]} ranking.json id display_name "
              "fitness_strategy genome_path eval_fitness n_lives "
              "[cells_per_life] [avg_lifetime_s] [pills_per_life] [ghosts_per_life]"
              "[max_stuck_s]",
              file=sys.stderr)
        sys.exit(1)

    ranking_path     = sys.argv[1]
    entry_id         = sys.argv[2]
    display_name     = sys.argv[3]
    fitness_strategy = sys.argv[4]
    genome_path      = sys.argv[5]
    eval_fitness     = float(sys.argv[6])
    n_lives          = int(sys.argv[7])
    cells_per_life   = _opt_float(sys.argv[8]  if len(sys.argv) > 8  else None)
    avg_lifetime_s   = _opt_float(sys.argv[9]  if len(sys.argv) > 9  else None)
    pills_per_life   = _opt_float(sys.argv[10] if len(sys.argv) > 10 else None)
    ghosts_per_life  = _opt_float(sys.argv[11] if len(sys.argv) > 11 else None)
    max_stuck_s      = _opt_float(sys.argv[12] if len(sys.argv) > 12 else None)

    with open(ranking_path) as f:
        ranking = json.load(f)

    # Find existing entry or create a new one.
    entry = None
    for e in ranking.get("entries", []):
        if e.get("id") == entry_id:
            entry = e
            break

    if entry is None:
        entry = {
            "id": entry_id,
            "display_name": display_name,
            "type": "neat",
            "ann_mode": "b1",
            "fitness_strategy": fitness_strategy,
            "strategy": None,
            "genome_path": genome_path,
            "stats": None,
        }
        ranking.setdefault("entries", []).append(entry)
    else:
        entry["genome_path"] = genome_path
        entry["display_name"] = display_name

    # Update stats.  Fields measured here (eval_fitness, eval metrics) are always
    # written.  max_stuck_s comes only from local; leave it unchanged if present.
    stats = entry.get("stats") or {}
    stats["eval_fitness"]    = eval_fitness
    stats["n_lives_sampled"] = n_lives
    if cells_per_life   is not None: stats["cells_per_life"]   = cells_per_life
    if avg_lifetime_s   is not None: stats["avg_lifetime_s"]   = avg_lifetime_s
    if pills_per_life   is not None: stats["pills_per_life"]   = pills_per_life
    if ghosts_per_life  is not None: stats["ghosts_per_life"]  = ghosts_per_life
    # Fix 3: max_stuck_s is now measured by eval_top --seed; set it when provided,
    # otherwise preserve any value that was previously measured.
    if max_stuck_s      is not None: stats["max_stuck_s"]      = max_stuck_s
    stats.setdefault("cells_per_life",  None)
    stats.setdefault("avg_lifetime_s",  None)
    stats.setdefault("pills_per_life",  None)
    stats.setdefault("ghosts_per_life", None)
    stats.setdefault("max_stuck_s",     None)
    entry["stats"] = stats

    ranking["updated_at"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    # Write atomically via a temp file.
    tmp = ranking_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(ranking, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, ranking_path)

    print(entry_id)

if __name__ == "__main__":
    main()
