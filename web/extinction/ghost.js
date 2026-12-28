// ghost.js — JS port of entities/Ghost.lua + entities/GridActor.lua physics.
//
// Mirrors export_ghost_trace.lua exactly:
//   point_to_cell, cell_to_center, is_blocked, is_corridor, find_next_direction,
//   update_tick — all with the same IEEE 754 double operations so the results
//   are bit-for-bit identical to the Lua reference.
//
// Usage:
//   const ghost = new Ghost({ grid, home: {x,y}, tryOrder: [1..4], tilesize });
//   ghost.reset(cellX, cellY, direction);
//   ghost.update(dt, speed);   // one tick
//   ghost.x, ghost.y, ghost.cellX, ghost.cellY, ghost.direction

const OPPOSITE = { up: "down", down: "up", left: "right", right: "left" };
// 1-indexed try_order values → direction names (index 1=up 2=down 3=left 4=right)
const DIR_NAMES = ["up", "down", "left", "right"];  // accessed as DIR_NAMES[idx-1]
const DIR_DELTA = {
  up:    { dcx:  0, dcy: -1 },
  down:  { dcx:  0, dcy:  1 },
  left:  { dcx: -1, dcy:  0 },
  right: { dcx:  1, dcy:  0 },
};

export class Ghost {
  // grid: 2D array of 0/1, grid[cy-1][cx-1], 1-indexed cell coords
  // home: { x, y } 1-indexed cell coordinates
  // tryOrder: array of 1..4 (order in which directions are tried)
  // tilesize: pixels per cell (must be 20 for the reference map)
  constructor({ grid, home, tryOrder, tilesize }) {
    this._grid      = grid;
    this._home      = home;
    this._tryOrder  = tryOrder;
    this._tilesize  = tilesize;
    this._x = 0; this._y = 0;
    this._cx = 0; this._cy = 0;
    this._direction = "idle";
    this._debounce  = true;
    this._alreadyCentered = false;
  }

  get x()         { return this._x; }
  get y()         { return this._y; }
  get cellX()     { return this._cx; }
  get cellY()     { return this._cy; }
  get direction() { return this._direction; }

  reset(cellX, cellY, direction) {
    this._cx = cellX;
    this._cy = cellY;
    const c = this._cellToCenter(cellX, cellY);
    this._x = c.px;
    this._y = c.py;
    this._direction = direction;
    this._debounce  = true;   // Ghost:set_direction sets _debounce = true
    this._alreadyCentered = false;
  }

  // One physics tick — mirrors update_tick() in export_ghost_trace.lua exactly.
  update(dt, speed) {
    // 1. update_cell: recompute cx, cy from pixel position
    const prevCx = this._cx, prevCy = this._cy;
    const nc = this._pointToCell(this._x, this._y);
    this._cx = nc.cx; this._cy = nc.cy;
    const changedCell = (this._cx !== prevCx || this._cy !== prevCy);

    // 2. cell in front of current direction
    let fcx = this._cx, fcy = this._cy;
    if      (this._direction === "up")    fcy--;
    else if (this._direction === "down")  fcy++;
    else if (this._direction === "left")  fcx--;
    else if (this._direction === "right") fcx++;

    if (this._isBlocked(fcx, fcy)) {
      // wall: center on current cell, pick new direction, no move this tick
      const c = this._cellToCenter(this._cx, this._cy);
      this._x = c.px; this._y = c.py;
      this._debounce = false;
      this._findNextDirection();
    } else {
      if (changedCell) {
        this._debounce = false;
        this._alreadyCentered = false;
      }

      const c = this._cellToCenter(this._cx, this._cy);
      const d = Math.hypot(this._x - c.px, this._y - c.py);
      if (d < speed * dt && !this._alreadyCentered) {
        this._alreadyCentered = true;
        if (this._direction === "up" || this._direction === "down") {
          this._y = c.py;
        } else if (this._direction === "left" || this._direction === "right") {
          this._x = c.px;
        }
        this._findNextDirection();
      }

      if (this._direction !== "idle") {
        const delta = DIR_DELTA[this._direction];
        this._x += delta.dcx * speed * dt;
        this._y += delta.dcy * speed * dt;
      }
    }
  }

  // ---- private ----

  _isBlocked(cx, cy) {
    const row = this._grid[cy - 1];
    if (!row) return true;
    const v = row[cx - 1];
    return (v === undefined || v !== 0);
  }

  _cellToCenter(cx, cy) {
    return {
      px: (cx - 1) * this._tilesize + Math.ceil(this._tilesize / 2),
      py: (cy - 1) * this._tilesize + Math.ceil(this._tilesize / 2),
    };
  }

  _pointToCell(x, y) {
    return {
      cx: Math.floor(x / this._tilesize) + 1,
      cy: Math.floor(y / this._tilesize) + 1,
    };
  }

  _isCorridor(cx, cy) {
    const up    = !this._isBlocked(cx, cy - 1);
    const down  = !this._isBlocked(cx, cy + 1);
    const left  = !this._isBlocked(cx - 1, cy);
    const right = !this._isBlocked(cx + 1, cy);
    if (up && down && !left && !right) return true;
    if (!up && !down && left && right) return true;
    return false;
  }

  // Mirrors find_next_direction() in export_ghost_trace.lua: go_home (closest to
  // home cell using <=, last-equal-wins).
  _findNextDirection() {
    if (this._debounce) return;
    this._debounce = true;

    if (this._isCorridor(this._cx, this._cy)) return;

    const opp = OPPOSITE[this._direction];
    const possible = [];
    for (const idx of this._tryOrder) {   // idx is 1-indexed
      const dir = DIR_NAMES[idx - 1];
      const delta = DIR_DELTA[dir];
      const nx = this._cx + delta.dcx;
      const ny = this._cy + delta.dcy;
      if (!this._isBlocked(nx, ny) && dir !== opp) {
        possible.push({ nx, ny, dir });
      }
    }

    if (possible.length === 0) {
      this._direction = "idle";
      return;
    }

    // go_home: get_closest uses <=, so last-equal-wins (matches Lua)
    const hx = this._home.x, hy = this._home.y;
    let best = 0;
    let bestDist = Math.hypot(possible[0].nx - hx, possible[0].ny - hy);
    for (let i = 1; i < possible.length; i++) {
      const d = Math.hypot(possible[i].nx - hx, possible[i].ny - hy);
      if (d <= bestDist) { best = i; bestDist = d; }
    }
    this._direction = possible[best].dir;
  }
}
