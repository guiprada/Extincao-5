#!/usr/bin/env python3
"""
tools/update_ranking.py

Upserts a NEAT champion entry in web/extinction/champions/ranking.json.
Called by tools/train_skills.sh after each successful publish round.

Usage:
    python3 tools/update_ranking.py <ranking.json> <id> <display_name> \
        <fitness_strategy> <genome_path> <eval_fitness> <n_lives>

Exits 0 on success, 1 on error.
Prints the resulting entry id on stdout.
"""

import json
import sys
import os
from datetime import datetime, timezone

def main():
    if len(sys.argv) != 8:
        print(f"usage: {sys.argv[0]} ranking.json id display_name "
              "fitness_strategy genome_path eval_fitness n_lives", file=sys.stderr)
        sys.exit(1)

    ranking_path   = sys.argv[1]
    entry_id       = sys.argv[2]
    display_name   = sys.argv[3]
    fitness_strategy = sys.argv[4]
    genome_path    = sys.argv[5]
    eval_fitness   = float(sys.argv[6])
    n_lives        = int(sys.argv[7])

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

    # Update stats: preserve previously measured fields (cells_per_life etc.)
    # so local can fill them without us clobbering them.
    stats = entry.get("stats") or {}
    stats["eval_fitness"]   = eval_fitness
    stats["n_lives_sampled"] = n_lives
    # Only set null-safe defaults for fields local hasn't filled yet.
    stats.setdefault("cells_per_life",  None)
    stats.setdefault("avg_lifetime_s",  None)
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
