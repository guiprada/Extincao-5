// specialists.js — JS port of AutoPlayerAnnModes baseline strategies.
//
// Exact port of the helper and update functions in entities/AutoPlayerAnnModes.lua,
// translated to work on the JS Grid/Player objects from game.js.
//
// STRATEGY INTERFACE
//   strategyFn(player, grid, ghosts, pills, ghostState, spl, rng)
//
//   player    : Player instance; strategy sets player._nextDirection.
//   grid      : Grid from game.js (isBlocked, enabledDirections).
//   ghosts    : [{ cellX, cellY }, …]  — active-ghost _gridCell snapshots this tick.
//   pills     : [{ cellX, cellY }, …]  — pill _gridCell snapshots this tick.
//   ghostState: "scattering" | "chasing" | "frightened"
//   spl       : search_path_length (default 5 from trace meta)
//   rng       : (lo, hi) → integer in [lo,hi]  — draws from the same RNG pool used
//               for ghost wander and player respawn in GameState._nextDraw().
//
// Tests (full_test.html sections 19-22) verify logic against the full_trace grid.

// ---- distance helpers (match distance_to_class_x / distance_to_class_y) ---------

// Scan right (dx=+1) or left (dx=-1) for actors in the same row.
// Stops at a wall and returns spl; returns distance i if actor found at step i.
function actorDistX(grid, cx, cy, dx, actors, spl) {
  for (let i = 1; i <= spl; i++) {
    const nx = cx + dx * i;
    if (grid.isBlocked(nx, cy)) return spl;
    for (const a of actors) if (a.cellX === nx && a.cellY === cy) return i;
  }
  return spl;
}

// Scan down (dy=+1) or up (dy=-1) for actors in the same column.
function actorDistY(grid, cx, cy, dy, actors, spl) {
  for (let i = 1; i <= spl; i++) {
    const ny = cy + dy * i;
    if (grid.isBlocked(cx, ny)) return spl;
    for (const a of actors) if (a.cellX === cx && a.cellY === ny) return i;
  }
  return spl;
}

// distance_to_class in a named direction.
function actorDistDir(grid, cx, cy, dir, actors, spl) {
  if (dir === "up")    return actorDistY(grid, cx, cy, -1, actors, spl);
  if (dir === "down")  return actorDistY(grid, cx, cy,  1, actors, spl);
  if (dir === "left")  return actorDistX(grid, cx, cy, -1, actors, spl);
  if (dir === "right") return actorDistX(grid, cx, cy,  1, actors, spl);
  return spl;
}

// ---- can_see_class ----------------------------------------------------------------
// Find nearest actor across all enabled directions.
// Matches Lua: initial best_distance = spl, only strict < updates → actors at
// distance = spl are NOT visible.
// Order: up → down → left → right (matches Lua's i=1,2 then i=3,4 loops).
export function canSeeClass(grid, cx, cy, enabledDirs, actors, spl) {
  let found = false, bestDist = spl, bestDir = null;
  if (enabledDirs.up) {
    const d = actorDistY(grid, cx, cy, -1, actors, spl);
    if (d < bestDist) { found = true; bestDist = d; bestDir = "up"; }
  }
  if (enabledDirs.down) {
    const d = actorDistY(grid, cx, cy,  1, actors, spl);
    if (d < bestDist) { found = true; bestDist = d; bestDir = "down"; }
  }
  if (enabledDirs.left) {
    const d = actorDistX(grid, cx, cy, -1, actors, spl);
    if (d < bestDist) { found = true; bestDist = d; bestDir = "left"; }
  }
  if (enabledDirs.right) {
    const d = actorDistX(grid, cx, cy,  1, actors, spl);
    if (d < bestDist) { found = true; bestDist = d; bestDir = "right"; }
  }
  return found ? { found: true, dist: bestDist, dir: bestDir } : { found: false };
}

// ---- is_direction_good -----------------------------------------------------------
// A direction is "good" if it is open (not blocked one cell ahead) and, in
// non-frightened state, the nearest ghost in that direction is > 3 cells away.
export function isDirectionGood(grid, cx, cy, enabledDirs, dir, ghostState, ghosts, spl) {
  if (!enabledDirs[dir]) return false;
  if (ghostState === "frightened") return true;
  return actorDistDir(grid, cx, cy, dir, ghosts, spl) > 3;
}

// ---- find_good_direction ---------------------------------------------------------
// Iterate ghost-distance thresholds from high to low (normal) or low to high
// (frightened), preferring perpendicular directions when moving vertically.
// Returns direction string or null if nothing found.
export function findGoodDirection(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, spl) {
  const preferX = (currentDir === "up" || currentDir === "down");
  if (ghostState !== "frightened") {
    for (let v = spl; v >= 0; v--) {
      if (preferX) {
        if (enabledDirs.left  && actorDistX(grid, cx, cy, -1, ghosts, spl) >= v) return "left";
        if (enabledDirs.right && actorDistX(grid, cx, cy,  1, ghosts, spl) >= v) return "right";
        if (enabledDirs.up    && actorDistY(grid, cx, cy, -1, ghosts, spl) >= v) return "up";
        if (enabledDirs.down  && actorDistY(grid, cx, cy,  1, ghosts, spl) >= v) return "down";
      } else {
        if (enabledDirs.up    && actorDistY(grid, cx, cy, -1, ghosts, spl) >= v) return "up";
        if (enabledDirs.down  && actorDistY(grid, cx, cy,  1, ghosts, spl) >= v) return "down";
        if (enabledDirs.left  && actorDistX(grid, cx, cy, -1, ghosts, spl) >= v) return "left";
        if (enabledDirs.right && actorDistX(grid, cx, cy,  1, ghosts, spl) >= v) return "right";
      }
    }
  } else {
    for (let v = 0; v <= spl; v++) {
      if (preferX) {
        if (enabledDirs.left  && actorDistX(grid, cx, cy, -1, ghosts, spl) < v) return "left";
        if (enabledDirs.right && actorDistX(grid, cx, cy,  1, ghosts, spl) < v) return "right";
        if (enabledDirs.up    && actorDistY(grid, cx, cy, -1, ghosts, spl) < v) return "up";
        if (enabledDirs.down  && actorDistY(grid, cx, cy,  1, ghosts, spl) < v) return "down";
      } else {
        if (enabledDirs.up    && actorDistY(grid, cx, cy, -1, ghosts, spl) < v) return "up";
        if (enabledDirs.down  && actorDistY(grid, cx, cy,  1, ghosts, spl) < v) return "down";
        if (enabledDirs.left  && actorDistX(grid, cx, cy, -1, ghosts, spl) < v) return "left";
        if (enabledDirs.right && actorDistX(grid, cx, cy,  1, ghosts, spl) < v) return "right";
      }
    }
  }
  return null;
}

// ---- RNG helpers (match qpd.random.choose in Lua) --------------------------------

function randomDirection(rng) {
  return ["up", "down", "left", "right"][rng(1, 4) - 1];
}

// Pick from the three directions that are not currentDir.
// Falls back to all 4 when currentDir is "idle" or unknown.
function differentRandomDirection(currentDir, rng) {
  const opts = {
    up:    ["down", "left", "right"],
    down:  ["up",   "left", "right"],
    left:  ["up",   "down", "right"],
    right: ["up",   "down", "left"],
  };
  const choices = opts[currentDir] || ["up", "down", "left", "right"];
  return choices[rng(1, choices.length) - 1];
}

// grid:get_random_valid_direction: pick from open (non-blocked) directions.
function randomValidDirection(grid, cx, cy, rng) {
  const e = grid.enabledDirections(cx, cy);
  const dirs = ["up", "down", "left", "right"].filter(d => e[d]);
  if (dirs.length === 0) return "idle";
  return dirs[rng(1, dirs.length) - 1];
}

// self:set_different_random_valid_direction: open directions excluding currentDir.
// Falls back to any valid direction if none qualify.
function differentRandomValidDirection(grid, cx, cy, currentDir, rng) {
  const e = grid.enabledDirections(cx, cy);
  const dirs = ["up", "down", "left", "right"].filter(d => e[d] && d !== currentDir);
  if (dirs.length === 0) return randomValidDirection(grid, cx, cy, rng);
  return dirs[rng(1, dirs.length) - 1];
}

// ---- compound baseline helpers ---------------------------------------------------

function baselineNextDir(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, spl, rng) {
  if (isDirectionGood(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, spl)) {
    return currentDir;
  }
  return findGoodDirection(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, spl)
    ?? randomValidDirection(grid, cx, cy, rng);
}

function baselinePillNextDir(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, pills, spl, rng) {
  if (ghostState !== "frightened") {
    const pill = canSeeClass(grid, cx, cy, enabledDirs, pills, spl);
    if (pill.found && actorDistDir(grid, cx, cy, currentDir, ghosts, spl) > pill.dist) {
      return pill.dir;
    }
  }
  return baselineNextDir(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, spl, rng);
}

function baselinePillGhostNextDir(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, pills, spl, rng) {
  if (ghostState === "frightened") {
    const ghost = canSeeClass(grid, cx, cy, enabledDirs, ghosts, spl);
    if (ghost.found) return ghost.dir;
  }
  return baselinePillNextDir(grid, cx, cy, enabledDirs, currentDir, ghostState, ghosts, pills, spl, rng);
}

// ---- exported specialist strategies ---------------------------------------------

export const specialists = {

  // Always pick any direction, every tick.
  baseline_full_random(player, grid, ghosts, pills, ghostState, spl, rng) {
    player._nextDirection = randomDirection(rng);
  },

  // Always pick an open (not-blocked-ahead) direction, every tick.
  baseline_valid_full_random(player, grid, ghosts, pills, ghostState, spl, rng) {
    player._nextDirection = randomValidDirection(grid, player._cx, player._cy, rng);
  },

  // Change direction only when the player is stuck (direction == idle).
  baseline_collide_random(player, grid, ghosts, pills, ghostState, spl, rng) {
    if (player._direction === "idle") {
      player._nextDirection = differentRandomDirection(player._direction, rng);
    }
  },

  // Change to a random different direction when the current one is unsafe.
  baseline_random(player, grid, ghosts, pills, ghostState, spl, rng) {
    const enabledDirs = grid.enabledDirections(player._cx, player._cy);
    if (!isDirectionGood(grid, player._cx, player._cy, enabledDirs, player._direction, ghostState, ghosts, spl)) {
      player._nextDirection = differentRandomDirection(player._direction, rng);
    }
  },

  // Like baseline_random but only picks open directions.
  baseline_valid_random(player, grid, ghosts, pills, ghostState, spl, rng) {
    const enabledDirs = grid.enabledDirections(player._cx, player._cy);
    if (!isDirectionGood(grid, player._cx, player._cy, enabledDirs, player._direction, ghostState, ghosts, spl)) {
      player._nextDirection = differentRandomValidDirection(grid, player._cx, player._cy, player._direction, rng);
    }
  },

  // Heuristic: stay on current direction if safe; find ghost-evading direction; fallback random.
  baseline(player, grid, ghosts, pills, ghostState, spl, rng) {
    const cx = player._cx, cy = player._cy;
    const enabledDirs = grid.enabledDirections(cx, cy);
    player._nextDirection = baselineNextDir(grid, cx, cy, enabledDirs, player._direction, ghostState, ghosts, spl, rng);
  },

  // baseline + opportunistically collect nearby pills when no ghost is in the way.
  baseline_pill(player, grid, ghosts, pills, ghostState, spl, rng) {
    const cx = player._cx, cy = player._cy;
    const enabledDirs = grid.enabledDirections(cx, cy);
    player._nextDirection = baselinePillNextDir(grid, cx, cy, enabledDirs, player._direction, ghostState, ghosts, pills, spl, rng);
  },

  // baseline_pill + chase frightened ghosts.
  baseline_pill_ghost(player, grid, ghosts, pills, ghostState, spl, rng) {
    const cx = player._cx, cy = player._cy;
    const enabledDirs = grid.enabledDirections(cx, cy);
    player._nextDirection = baselinePillGhostNextDir(grid, cx, cy, enabledDirs, player._direction, ghostState, ghosts, pills, spl, rng);
  },
};

// All specialist names in definition order.
export const SPECIALIST_NAMES = Object.keys(specialists);
