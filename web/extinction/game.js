// game.js — live Extincao-5 game simulation in JS.
//
// Implements the same physics as the Lua game:
//   GridActor relay cornering, Ghost (scatter/chase/frighten),
//   Pill timer, GameState update loop matching extinction.lua.
//
// Two exports:
//   GameState   — full running simulation (for index.html demo)
//   loadTrace   — fetch+parse trace.json (shared with full_test.html)
//
// ANN forward pass is NOT included here; import from ann.js.

// ---- constants ----
const OPPOSITE = { up: "down", down: "up", left: "right", right: "left" };
const DIR_DELTA = {
  up:    { dcx:  0, dcy: -1 },
  down:  { dcx:  0, dcy:  1 },
  left:  { dcx: -1, dcy:  0 },
  right: { dcx:  1, dcy:  0 },
};
const DIR_NAMES = ["up", "down", "left", "right"];  // 1-indexed → DIR_NAMES[idx-1]

// ---- Grid ----
// Wraps the trace's 2D grid array with helpers mirroring qpd/grid.lua.
export class Grid {
  constructor(gridArray, tilesize) {
    this._g  = gridArray;
    this._h  = gridArray.length;
    this._w  = gridArray[0].length;
    this.tilesize = tilesize;
  }

  isBlocked(cx, cy) {
    if (cy < 1 || cy > this._h || cx < 1 || cx > this._w) return true;
    return this._g[cy - 1][cx - 1] !== 0;
  }

  cellToCenter(cx, cy) {
    const ts = this.tilesize;
    return {
      x: (cx - 1) * ts + Math.ceil(ts / 2),
      y: (cy - 1) * ts + Math.ceil(ts / 2),
    };
  }

  pointToCell(x, y) {
    const ts = this.tilesize;
    return {
      cx: Math.floor(x / ts) + 1,
      cy: Math.floor(y / ts) + 1,
    };
  }

  enabledDirections(cx, cy) {
    return {
      up:    !this.isBlocked(cx, cy - 1),
      down:  !this.isBlocked(cx, cy + 1),
      left:  !this.isBlocked(cx - 1, cy),
      right: !this.isBlocked(cx + 1, cy),
    };
  }

  isCorridor(cx, cy) {
    const e = this.enabledDirections(cx, cy);
    if (e.up && e.down && !e.left && !e.right) return true;
    if (!e.up && !e.down && e.left && e.right) return true;
    return false;
  }
}

// ---- Ghost ----
// Mirrors Ghost.lua + GridActor.lua update(). Handles scattering, chasing,
// frightened. Supply invalidCells (array of [x,y]) for frightened wander.
export class Ghost {
  constructor({ grid, homeCell, tryOrder, tilesize, targetOffset, invalidCells }) {
    this._grid        = grid;         // Grid instance
    this._home        = homeCell;     // {x, y} 1-indexed cell
    this._tryOrder    = tryOrder;     // array of 1..4
    this._ts          = tilesize;
    this._targetOffset = targetOffset || 0;
    this._invalidCells = invalidCells || [];

    this._x  = 0; this._y  = 0;
    this._cx = 0; this._cy = 0;
    this._direction = "idle";
    this._debounce  = true;
    this._alreadyCentered = false;
    this.isActive = true;
  }

  get x()         { return this._x; }
  get y()         { return this._y; }
  get cellX()     { return this._cx; }
  get cellY()     { return this._cy; }
  get direction() { return this._direction; }

  reset(cx, cy, dir) {
    this._cx = cx; this._cy = cy;
    const c = this._grid.cellToCenter(cx, cy);
    this._x = c.x; this._y = c.y;
    this._direction = dir || "idle";
    this._debounce  = true;
    this._alreadyCentered = false;
    this.isActive = true;
  }

  // One physics tick (mirrors Ghost.lua:update).
  // ghostState: "scattering" | "chasing" | "frightened"
  // playerCell: {x, y} for chasing
  // playerDir:  direction string for chasing
  // rng: function() → integer 1..invalidCells.length  (for frightened wander)
  update(dt, speed, ghostState, playerCell, playerDir, rng) {
    if (!this.isActive) return;

    this._state     = ghostState;
    this._playerCell = playerCell;
    this._playerDir  = playerDir;
    this._rng        = rng || (() => Math.floor(Math.random() * this._invalidCells.length) + 1);

    // update_cell: recompute cx, cy from pixel position
    const prevCx = this._cx, prevCy = this._cy;
    const nc = this._grid.pointToCell(this._x, this._y);
    this._cx = nc.cx; this._cy = nc.cy;
    if (this._cx !== prevCx || this._cy !== prevCy) {
      this._debounce = false;
      this._alreadyCentered = false;
    }

    // cell in front
    let fcx = this._cx, fcy = this._cy;
    if      (this._direction === "up")    fcy--;
    else if (this._direction === "down")  fcy++;
    else if (this._direction === "left")  fcx--;
    else if (this._direction === "right") fcx++;

    if (this._grid.isBlocked(fcx, fcy)) {
      const c = this._grid.cellToCenter(this._cx, this._cy);
      this._x = c.x; this._y = c.y;
      this._debounce = false;
      this._findNextDirection();
    } else {
      const c = this._grid.cellToCenter(this._cx, this._cy);
      const d = Math.hypot(this._x - c.x, this._y - c.y);
      if (d < speed * dt && !this._alreadyCentered) {
        this._alreadyCentered = true;
        if (this._direction === "up" || this._direction === "down") {
          this._y = c.y;
        } else if (this._direction === "left" || this._direction === "right") {
          this._x = c.x;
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

  _findNextDirection() {
    if (this._debounce) return;
    this._debounce = true;

    if (this._grid.isCorridor(this._cx, this._cy)) return;

    const opp = OPPOSITE[this._direction];
    const possible = [];
    for (const idx of this._tryOrder) {
      const dir = DIR_NAMES[idx - 1];
      const delta = DIR_DELTA[dir];
      const nx = this._cx + delta.dcx;
      const ny = this._cy + delta.dcy;
      if (!this._grid.isBlocked(nx, ny) && dir !== opp) {
        possible.push({ nx, ny, dir });
      }
    }

    if (possible.length === 0) { this._direction = "idle"; return; }

    let target;
    if (this._state === "scattering") {
      target = { x: this._home.x, y: this._home.y };
    } else if (this._state === "chasing") {
      target = this._chaseTarget();
    } else {  // frightened
      target = this._wanderTarget();
    }

    // get_closest: last-equal-wins (<=)
    let best = 0;
    let bestDist = Math.hypot(possible[0].nx - target.x, possible[0].ny - target.y);
    for (let i = 1; i < possible.length; i++) {
      const d = Math.hypot(possible[i].nx - target.x, possible[i].ny - target.y);
      if (d <= bestDist) { best = i; bestDist = d; }
    }
    this._direction = possible[best].dir;
  }

  _chaseTarget() {
    const p = this._playerCell || { x: this._cx, y: this._cy };
    const off = this._targetOffset;
    const dmap = {
      up:    { dx:  0, dy: -1 },
      down:  { dx:  0, dy:  1 },
      left:  { dx: -1, dy:  0 },
      right: { dx:  1, dy:  0 },
      idle:  { dx:  0, dy:  0 },
    };
    const d = dmap[this._playerDir] || dmap.idle;
    return { x: p.x + off * d.dx, y: p.y + off * d.dy };
  }

  _wanderTarget() {
    const draw = this._rng();
    const cell = this._invalidCells[(draw - 1) % this._invalidCells.length];
    return { x: cell[0], y: cell[1] };
  }
}

// ---- Player ----
// Mirrors AutoPlayer_NEAT + GridActor.lua update() for nb4_flat mode.
export class Player {
  constructor({ grid, ann, tilesize }) {
    this._grid  = grid;
    this._ann   = ann;
    this._ts    = tilesize;

    this._x  = 0; this._y  = 0;
    this._cx = 0; this._cy = 0;
    this._direction     = "idle";
    this._nextDirection = "idle";
    this._relayX        = 0;
    this._relayY        = 0;
    this._relayXCnt     = 0;
    this._relayYCnt     = 0;
    this._lastCx        = -1;
    this._lastCy        = -1;
    this.isActive       = true;
  }

  get x()         { return this._x; }
  get y()         { return this._y; }
  get cellX()     { return this._cx; }
  get cellY()     { return this._cy; }
  get direction() { return this._direction; }

  reset(cx, cy, dir) {
    this._cx = cx; this._cy = cy;
    const c = this._grid.cellToCenter(cx, cy);
    this._x = c.x; this._y = c.y;
    this._direction     = dir || "idle";
    this._nextDirection = dir || "idle";
    this._relayX = 0; this._relayY = 0;
    this._relayXCnt = 0; this._relayYCnt = 0;
    this._lastCx = -1; this._lastCy = -1;
    this.isActive = true;
  }

  // Compute nb4_flat 17 inputs and run ANN; set _nextDirection.
  // ghosts: array of {cx, cy} (cell, 1-indexed)
  // pills: array of {cx, cy}
  // ghostState: string
  // spl: search_path_length (from trace meta)
  computeANN(ghosts, pills, ghostState, spl) {
    const prevDir = this._nextDirection;
    const cx = this._cx, cy = this._cy;

    const inp = [
      prevDir === "up"    ? 1 : 0,
      prevDir === "down"  ? 1 : 0,
      prevDir === "left"  ? 1 : 0,
      prevDir === "right" ? 1 : 0,
      this._wallDist(cx, cy,  0, -1, spl) / spl,  // up wall
      this._wallDist(cx, cy,  0,  1, spl) / spl,  // down wall
      this._wallDist(cx, cy, -1,  0, spl) / spl,  // left wall
      this._wallDist(cx, cy,  1,  0, spl) / spl,  // right wall
      this._actorDist(cx, cy,  0, -1, ghosts, spl) / spl,
      this._actorDist(cx, cy,  0,  1, ghosts, spl) / spl,
      this._actorDist(cx, cy, -1,  0, ghosts, spl) / spl,
      this._actorDist(cx, cy,  1,  0, ghosts, spl) / spl,
      this._actorDist(cx, cy,  0, -1, pills,  spl) / spl,
      this._actorDist(cx, cy,  0,  1, pills,  spl) / spl,
      this._actorDist(cx, cy, -1,  0, pills,  spl) / spl,
      this._actorDist(cx, cy,  1,  0, pills,  spl) / spl,
      ghostState === "frightened" ? 1 : 0,
    ];

    const out = this._ann.getOutputs(inp);
    let bestIdx = 0, bestVal = out[0];
    for (let i = 1; i < out.length; i++) {
      if (out[i] > bestVal) { bestIdx = i; bestVal = out[i]; }
    }
    const dirs = ["up", "down", "left", "right"];
    this._nextDirection = dirs[bestIdx] || "idle";
    return { inputs: inp, outputs: out };
  }

  // find_collision_in_path (wall scan)
  _wallDist(cx, cy, ddx, ddy, spl) {
    for (let i = 1; i <= spl; i++) {
      if (this._grid.isBlocked(cx + ddx * i, cy + ddy * i)) return i;
    }
    return spl;
  }

  // distance_to_class (actor scan: stops at wall OR finds actor)
  _actorDist(cx, cy, ddx, ddy, actors, spl) {
    for (let i = 1; i <= spl; i++) {
      const nx = cx + ddx * i, ny = cy + ddy * i;
      if (this._grid.isBlocked(nx, ny)) return spl;
      for (const a of actors) {
        if (a.cellX === nx && a.cellY === ny) return i;
      }
    }
    return spl;
  }

  // One physics tick (mirrors GridActor.lua:update).
  update(dt, speed) {
    if (!this.isActive) return;

    // apply next_direction with relay cornering
    const nd = this._nextDirection;
    if (nd !== "idle") {
      const c = this._grid.cellToCenter(this._cx, this._cy);
      const en = this._grid.enabledDirections(this._cx, this._cy);
      if ((nd === "up" || nd === "down") && en[nd]) {
        this._direction = nd;
        this._relayX    = this._x - c.x;
        this._relayXCnt = 2;
      } else if ((nd === "left" || nd === "right") && en[nd]) {
        this._direction = nd;
        this._relayY    = this._y - c.y;
        this._relayYCnt = 2;
      }
    }

    // wall collision
    if (this._isFrontWall()) {
      this._direction     = "idle";
      this._nextDirection = "idle";
      this._centerOnCell();
      this._relayXCnt = 0; this._relayYCnt = 0;
    }

    // move
    if (this._direction !== "idle") {
      const d = DIR_DELTA[this._direction];
      this._x += d.dcx * speed * dt;
      this._y += d.dcy * speed * dt;
    }

    // update cell
    const nc = this._grid.pointToCell(this._x, this._y);
    if (nc.cx !== this._cx || nc.cy !== this._cy) {
      this._lastCx = this._cx; this._lastCy = this._cy;
      this._cx = nc.cx; this._cy = nc.cy;
    }

    // relay correction
    if (this._relayXCnt > 0) {
      this._x -= this._relayX / 2;
      this._relayXCnt--;
      if (this._relayXCnt === 0) this._centerOnCellX();
    }
    if (this._relayYCnt > 0) {
      this._y -= this._relayY / 2;
      this._relayYCnt--;
      if (this._relayYCnt === 0) this._centerOnCellY();
    }
  }

  _isFrontWall() {
    let fcx = this._cx, fcy = this._cy;
    if      (this._direction === "up")    fcy--;
    else if (this._direction === "down")  fcy++;
    else if (this._direction === "left")  fcx--;
    else if (this._direction === "right") fcx++;
    return this._grid.isBlocked(fcx, fcy);
  }

  _centerOnCell() {
    const c = this._grid.cellToCenter(this._cx, this._cy);
    this._x = c.x; this._y = c.y;
  }
  _centerOnCellX() {
    const c = this._grid.cellToCenter(this._cx, this._cy);
    this._x = c.x;
  }
  _centerOnCellY() {
    const c = this._grid.cellToCenter(this._cx, this._cy);
    this._y = c.y;
  }
}

// ---- Pill ----
export class Pill {
  constructor({ grid, tilesize }) {
    this._grid = grid;
    this._ts   = tilesize;
    this._x = 0; this._y = 0;
    this._cx = 0; this._cy = 0;
    this.inEffect  = false;
    this.isActive  = true;
    this._timer    = 0;
    this._maxTimer = 0;
  }

  get x()     { return this._x; }
  get y()     { return this._y; }
  get cellX() { return this._cx; }
  get cellY() { return this._cy; }

  reset(cx, cy, px, py) {
    this._cx = cx; this._cy = cy;
    this._x  = px; this._y  = py;
    this.inEffect = false;
    this.isActive = true;
    this._timer   = 0;
  }

  startEffect(pillEffectTime) {
    this.inEffect  = true;
    this._timer    = 0;
    this._maxTimer = pillEffectTime;
  }

  update(dt) {
    if (this.inEffect) {
      this._timer += dt;
      if (this._timer >= this._maxTimer) {
        this.inEffect = false;
        this._timer   = 0;
      }
    }
  }
}

// ---- GameState ----
// Full live simulation matching extinction.lua update order.
export class GameState {
  constructor(trace, ann) {
    const meta   = trace.meta;
    this._meta   = meta;
    this._ann    = ann;
    this._trace  = trace;

    const ts = meta.tilesize;
    this._grid = new Grid(trace.grid, ts);

    const ghostHomes = meta.ghost_homes;      // [[x,y], ...]
    const invalidCells = trace.invalid_cells; // [[x,y], ...]

    this._ghosts = trace.meta.init.ghosts.map((g, i) => {
      const home = ghostHomes[g.home - 1];
      const gh = new Ghost({
        grid:         this._grid,
        homeCell:     { x: home[0], y: home[1] },
        tryOrder:     g.try_order,
        tilesize:     ts,
        targetOffset: g.target_offset,
        invalidCells: invalidCells,
      });
      gh.reset(g.cell_x, g.cell_y, g.direction);
      return gh;
    });

    const initPlayer = trace.meta.init.player;
    this._player = new Player({ grid: this._grid, ann, tilesize: ts });
    this._player.reset(initPlayer.cell_x, initPlayer.cell_y, initPlayer.direction);
    this._player._nextDirection = initPlayer.direction;

    this._pills = trace.meta.init.pills.map(p => {
      const pill = new Pill({ grid: this._grid, tilesize: ts });
      pill.reset(p.cell_x, p.cell_y, p.x, p.y);
      return pill;
    });

    this._ghostState = trace.meta.init.ghost_state;
    this._ghostStateTimer = 0;
    this._scatterTime  = meta.ghost_scatter_time;
    this._chaseTime    = meta.ghost_chase_time;
    this._pillEffectTime = meta.pill_effect_time;
    this._playerSpeed = meta.player_speed;
    this._ghostSpeed  = meta.ghost_speed;
    this._dt = meta.dt;
    this._tick = 0;
    this._spl  = meta.search_path_length;  // = 5 from conf

    this._validCells   = trace.valid_cells;
    this._invalidCells = invalidCells;

    this._catchCount = 0;
    this.events = [];
  }

  get tick()        { return this._tick; }
  get ghostState()  { return this._ghostState; }
  get ghosts()      { return this._ghosts; }
  get player()      { return this._player; }
  get pills()       { return this._pills; }
  get grid()        { return this._grid; }
  get meta()        { return this._meta; }
  get catchCount()  { return this._catchCount; }

  get effectiveGhostState() {
    if (this._pills.some(pl => pl.inEffect)) return "frightened";
    return this._ghostState;
  }

  step() {
    this._tick++;
    const dt = this._dt;
    const p  = this._player;

    // --- pill timers ---
    for (const pill of this._pills) pill.update(dt);

    // --- ghost state timer (scatter ↔ chase cycle; frightened → scatter when pill expires) ---
    const gs = this._ghostState;
    this._ghostStateTimer += dt;
    if (gs === "scattering" && this._ghostStateTimer >= this._scatterTime) {
      this._ghostStateTimer -= this._scatterTime;
      this._ghostState = "chasing";
    } else if (gs === "chasing" && this._ghostStateTimer >= this._chaseTime) {
      this._ghostStateTimer -= this._chaseTime;
      this._ghostState = "scattering";
    } else if (gs === "frightened" && !this._pills.some(pl => pl.inEffect)) {
      // pill effect expired → back to scattering
      this._ghostState = "scattering";
      this._ghostStateTimer = 0;
    }

    const effectiveState = this.effectiveGhostState;

    // --- ghost physics (runs BEFORE player ANN so ANN sees post-movement ghost cells) ---
    for (const ghost of this._ghosts) {
      ghost.update(dt, this._ghostSpeed, effectiveState, {
        x: p.cellX, y: p.cellY,
      }, p.direction);
    }

    // --- player ANN (after ghosts have moved) ---
    const activeGhosts = this._ghosts.filter(g => g.isActive).map(g => ({
      cellX: g.cellX, cellY: g.cellY,
    }));
    const activePills = this._pills.filter(pl => pl.isActive && !pl.inEffect).map(pl => ({
      cellX: pl.cellX, cellY: pl.cellY,
    }));
    p.computeANN(activeGhosts, activePills, effectiveState, this._spl);

    // --- player physics ---
    p.update(dt, this._playerSpeed);

    // --- collision detection ---
    // ghost-player collision
    if (p.isActive) {
      for (let i = 0; i < this._ghosts.length; i++) {
        const g = this._ghosts[i];
        if (!g.isActive) continue;
        const dist = Math.hypot(p.x - g.x, p.y - g.y);
        if (dist < this._meta.tilesize) {
          if (effectiveState === "frightened") {
            this.events.push({ tick: this._tick, type: "ghost_eaten", ghostIdx: i });
            g.isActive = false;
            const vc = this._validCells[Math.floor(Math.random() * this._validCells.length)];
            g.reset(vc[0], vc[1], "idle");
          } else {
            this.events.push({ tick: this._tick, type: "player_caught" });
            p.isActive = false;
            this._catchCount++;
            // reset ghost state on capture (ghost_state_reset_on_autoplayer_capture = true)
            this._ghostState = "scattering";
            this._ghostStateTimer = 0;
            for (const pill of this._pills) { pill.inEffect = false; pill._timer = 0; }
          }
          break;
        }
      }
    }

    // pill-player collision
    if (p.isActive) {
      for (const pill of this._pills) {
        if (!pill.inEffect && pill.isActive &&
            Math.hypot(p.x - pill.x, p.y - pill.y) < this._meta.tilesize) {
          this.events.push({ tick: this._tick, type: "pill_eaten" });
          pill.startEffect(this._pillEffectTime);
          this._ghostState = "frightened";
          this._ghostStateTimer = 0;
        }
      }
    }

    // --- respawn player if caught ---
    if (!p.isActive) {
      const vc = this._validCells[Math.floor(Math.random() * this._validCells.length)];
      p.reset(vc[0], vc[1], "idle");
      p._nextDirection = "idle";
    }

    return this;
  }

  reset() {
    // Re-initialize from trace init state.
    const meta = this._meta;
    const ts   = meta.tilesize;
    const initGhosts = meta.init.ghosts;
    for (let i = 0; i < this._ghosts.length; i++) {
      const g = initGhosts[i];
      this._ghosts[i].reset(g.cell_x, g.cell_y, g.direction);
    }
    const ip = meta.init.player;
    this._player.reset(ip.cell_x, ip.cell_y, ip.direction);
    this._player._nextDirection = ip.direction;
    const initPills = meta.init.pills;
    for (let i = 0; i < this._pills.length; i++) {
      const p = initPills[i];
      this._pills[i].reset(p.cell_x, p.cell_y, p.x, p.y);
    }
    this._ghostState      = meta.init.ghost_state;
    this._ghostStateTimer = 0;
    this._tick            = 0;
    this._catchCount      = 0;
    this.events           = [];
  }
}

export async function loadTrace(url) {
  const r = await fetch(url);
  if (!r.ok) throw new Error(`trace HTTP ${r.status}: ${url}`);
  return r.json();
}
