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
    // idle direction: allow _findNextDirection to run on first tick
    this._debounce  = (!!dir && dir !== "idle");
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
    if (!this._playerCell) return { x: this._home.x, y: this._home.y };
    const p = this._playerCell;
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
// Mirrors AutoPlayer_NEAT + GridActor.lua update().
// The ANN modes of AutoPlayerAnnModes.lua that are ported, by network shape
// (inputs>outputs). A genome of any other shape is refused.
const ANN_MODES = { "17>4": "nb4_flat", "12>1": "b1" };

function annMode(ann) {
  if (!ann || !ann.layers) return "specialist";  // baseline strategy, no ANN
  const shape = `${ann.layers[0].length}>${ann.layers[ann.layers.length - 1].length}`;
  if (!ANN_MODES[shape]) throw new Error(`unsupported champion: network shape ${shape}`);
  return ANN_MODES[shape];
}

const ROTATE_LEFT  = { up: "left",  left: "down",  down: "right", right: "up" };
const ROTATE_RIGHT = { up: "right", right: "down", down: "left",  left: "up" };

export class Player {
  constructor({ grid, ann, tilesize }) {
    this._grid  = grid;
    this._ann   = ann;
    this._mode  = annMode(ann);
    this._ts    = tilesize;

    this._x  = 0; this._y  = 0;
    this._cx = 0; this._cy = 0;
    this._direction     = "idle";
    this._nextDirection = "idle";
    this._orientation   = "up";  // where b1 looks; a wall stop does not change it
    this._relayX        = 0;
    this._relayY        = 0;
    this._relayXCnt     = 0;
    this._relayYCnt     = 0;
    this._lastCx        = -1;
    this._lastCy        = -1;
    this._enabledDirs   = {};  // starts empty like Lua's _enabled_directions = {}
    this._strategy      = null;  // null for ANN modes; set via setStrategy() for specialists
    this.isActive       = true;
  }

  // Attach a specialist strategy function (from specialists.js).
  // Once set, computeANN() calls this instead of the ANN forward pass.
  setStrategy(strategyFn) {
    this._strategy = strategyFn;
    this._mode = "specialist";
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
    this._orientation   = "up";
    this._relayX = 0; this._relayY = 0;
    this._relayXCnt = 0; this._relayYCnt = 0;
    this._lastCx = -1; this._lastCy = -1;
    // _enabledDirs is NOT cleared: Lua's GridActor:reset keeps the previous life's.
    this.isActive = true;
  }

  // Compute the mode's inputs and run ANN (or strategy); set _nextDirection.
  // ghosts    : [{cellX,cellY}, …]  — _gridCell snapshots for this tick
  // pills     : [{cellX,cellY}, …]
  // ghostState: string
  // spl       : search_path_length (from trace meta)
  // rng       : (lo,hi)→int — optional RNG for specialist random moves
  computeANN(ghosts, pills, ghostState, spl, rng) {
    if (this._strategy) {
      const defaultRng = (lo, hi) => lo + Math.floor(Math.random() * (hi - lo + 1));
      this._strategy(this, this._grid, ghosts, pills, ghostState, spl, rng || defaultRng);
      return {};
    }
    return this._mode === "b1"
      ? this._computeB1(ghosts, pills, ghostState, spl)
      : this._computeNb4Flat(ghosts, pills, ghostState, spl);
  }

  // b1: 12 inputs relative to the orientation, one yes/no output: turn left.
  _computeB1(ghosts, pills, ghostState, spl) {
    const cx = this._cx, cy = this._cy;
    const front = this._orientation, back = OPPOSITE[front];
    const left = ROTATE_LEFT[front], right = ROTATE_RIGHT[front];
    const open = dir => {
      const d = DIR_DELTA[dir];
      return this._grid.isBlocked(cx + d.dcx, cy + d.dcy) ? 0 : 1;
    };
    const see = (dir, actors) => {
      const d = DIR_DELTA[dir];
      return this._actorDist(cx, cy, d.dcx, d.dcy, actors, spl) / spl;
    };
    const ahead = DIR_DELTA[front];

    const inp = [
      open(left),
      this._wallDist(cx, cy, ahead.dcx, ahead.dcy, spl) / spl,
      open(right),
      see(front, ghosts), see(back, ghosts), see(left, ghosts), see(right, ghosts),
      see(front, pills),  see(back, pills),  see(left, pills),  see(right, pills),
      ghostState === "frightened" ? 1 : 0,
    ];

    const out = this._ann.getOutputs(inp);
    if (out[0] === 1) this._orientation = left;
    this._nextDirection = this._orientation;
    return { inputs: inp, outputs: out };
  }

  _computeNb4Flat(ghosts, pills, ghostState, spl) {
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
    // Uses cached _enabledDirs (starts empty, like Lua's _enabled_directions = {}).
    // On first tick, _enabledDirs is empty so apply_next_direction is a no-op.
    const nd = this._nextDirection;
    if (nd !== "idle") {
      const c = this._grid.cellToCenter(this._cx, this._cy);
      const en = this._enabledDirs;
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
      this._centerOnCell();  // the relay counters keep running, as in Lua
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

    // update _enabledDirs when current cell differs from last-known-different cell
    // (mirrors Lua's: if _cell.x ~= _last_cell.x then _enabled_directions = get_enabled_directions())
    if (this._cx !== this._lastCx || this._cy !== this._lastCy) {
      this._enabledDirs = this._grid.enabledDirections(this._cx, this._cy);
    }

    // relay correction
    if (this._relayXCnt > 0) {
      this._x -= this._relayX / 2;
      this._relayXCnt--;
      if (this._relayXCnt === 0) {
        this._relayYCnt = 0;  // Lua's center_on_cell_x() ends both relays
        this._centerOnCellX();
      }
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
    this._timer    = 0;  // effect time left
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
    this._timer    = pillEffectTime;
  }

}

// ---- GameState ----
// Full live simulation matching extinction.lua update order exactly.
// ghost_target_spread in conf/extinction.conf
const TARGET_SPREAD = 5;

export class GameState {
  constructor(trace, ann) {
    const meta   = trace.meta;
    this._meta   = meta;
    this._ann    = ann;
    this._trace  = trace;

    const ts = meta.tilesize;
    this._grid = new Grid(trace.grid, ts);

    const ghostHomes   = meta.ghost_homes;
    const invalidCells = trace.invalid_cells;

    this._ghosts = trace.meta.init.ghosts.map(g => {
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

    this._ghostState      = trace.meta.init.ghost_state;
    this._scatterTime     = meta.ghost_scatter_time;
    this._chaseTime       = meta.ghost_chase_time;
    this._pillEffectTime  = meta.pill_effect_time;
    this._playerSpeed     = meta.player_speed;
    this._ghostSpeed      = meta.ghost_speed;
    this._dt              = meta.dt;
    this._tick            = 0;
    this._spl             = meta.search_path_length;

    this._validCells   = trace.valid_cells;
    this._invalidCells = invalidCells;

    this._catchCount = 0;
    this.events      = [];

    // Lua two-flag pill state machine (one-tick delay for frightened).
    this._gotPill       = false;  // set when player eats pill; cleared when pill expires
    this._pillIsInEffect = false; // set on next tick after eating; cleared when pill expires

    this._startStateTimer(this._scatterTime);

    // Draw replay: set _draws and _drawIdx from trace before running steps.
    this._draws   = null;
    this._drawIdx = 0;
  }

  get tick()               { return this._tick; }
  get ghostState()         { return this._ghostState; }
  get effectiveGhostState(){ return this._ghostState; }  // = 'frightened' when pillIsInEffect
  get ghosts()             { return this._ghosts; }
  get player()             { return this._player; }
  get pills()              { return this._pills; }
  get grid()               { return this._grid; }
  get meta()               { return this._meta; }
  get catchCount()         { return this._catchCount; }

  // math.random(lo, hi): the recorded draw when replaying, a fresh one otherwise.
  _nextDraw(lo, hi) {
    if (this._draws && this._drawIdx < this._draws.length) {
      return this._draws[this._drawIdx++];
    }
    return lo + Math.floor(Math.random() * (hi - lo + 1));
  }

  _randomValidCell() {
    return this._validCells[this._nextDraw(1, this._validCells.length) - 1];
  }

  // Scatter/chase countdown (qpd.timer). It remembers its last duration, which
  // is what Lua reuses when a pill ends.
  _startStateTimer(duration) {
    this._stateDuration = duration;
    this._stateTimeLeft = duration;
  }

  _setHome(ghost, homeIdx) {
    const h = this._meta.ghost_homes[homeIdx - 1];
    ghost._home = { x: h[0], y: h[1] };
  }

  // Ghost:reset(nil), used when an eaten ghost comes back. Draw order matters.
  _respawnGhost(ghost) {
    this._setHome(ghost, this._nextDraw(1, this._meta.ghost_homes.length));
    ghost._targetOffset = this._nextDraw(-TARGET_SPREAD, TARGET_SPREAD);
    const order = [1, 2, 3, 4];
    for (let i = 0; i < 4; i++) {
      const j = this._nextDraw(1, 4) - 1;
      [order[i], order[j]] = [order[j], order[i]];
    }
    ghost._tryOrder = order;
    const vc = this._randomValidCell();
    ghost.reset(vc[0], vc[1], this._randomValidDirection(vc[0], vc[1]));
  }

  // One full simulation tick, mirroring Lua's gs.update(dt) exactly.
  // Snapshot callback cb(this) fires at END of tick (after all physics).
  stepWithSnapshot(cb) {
    this._tick++;
    const dt = this._dt;
    const ts = this._meta.tilesize;
    const p  = this._player;

    // ── Step 1: pillsPopulation:update(dt) ──
    // Each actor is registered in the collision grid BEFORE it moves, so for the
    // rest of the tick pills and ghosts are seen and touched at _gridCell.
    for (const pill of this._pills) {
      pill._gridCell = { cellX: pill.cellX, cellY: pill.cellY };
      if (!pill.inEffect) continue;
      pill._timer -= dt;
      if (pill._timer <= 0) {
        this._gotPill = false;
        // Pill:reset() → new random valid cell + pixel offsets
        const vc = this._randomValidCell();
        const c  = this._grid.cellToCenter(vc[0], vc[1]);
        const lo = Math.ceil(-ts * 0.17), hi = Math.ceil(ts * 0.17);
        const ox = this._nextDraw(lo, hi);
        const oy = this._nextDraw(lo, hi);
        pill.reset(vc[0], vc[1], c.x + ox, c.y + oy);
        // Update _gridCell to new position so step-6 cannot re-trigger the effect
        // when the player is still at the old position in the same tick.
        pill._gridCell = { cellX: pill.cellX, cellY: pill.cellY };
      }
    }

    // ── Step 2: Ghost state machine (got_pill / pill_is_in_effect flags) ──
    if (this._gotPill && !this._pillIsInEffect) {
      // Pill eaten last tick → enter frightened this tick
      this._pillIsInEffect = true;
      this._ghostState = 'frightened';
      this._applyDirectionReversal();
    } else if (this._pillIsInEffect && !this._gotPill) {
      // Pill expired in step 1 → back to scattering; NO direction flip.
      // Lua: timer:reset() with no argument reuses the last duration.
      this._pillIsInEffect = false;
      this._ghostState     = 'scattering';
      this._startStateTimer(this._stateDuration);
    }
    // The scatter/chase timer is stopped while a pill is in effect.
    if (!this._pillIsInEffect) {
      this._stateTimeLeft -= dt;
      if (this._stateTimeLeft <= 0) {
        const chase = this._ghostState === 'scattering';
        this._ghostState = chase ? 'chasing' : 'scattering';
        this._applyDirectionReversal();
        this._startStateTimer(chase ? this._chaseTime : this._scatterTime);
      }
    }
    // effectiveState = this._ghostState ('frightened' when pillIsInEffect=true)
    const effectiveState = this._ghostState;

    // ── Step 5: GhostPopulation:update ──
    // For each ghost: if inactive → respawn; else collision check BEFORE movement → physics.
    const ghostsEatenThisTick = [];

    for (let i = 0; i < this._ghosts.length; i++) {
      const g = this._ghosts[i];

      if (!g.isActive) {
        // Eaten last tick → replaced now; not in the grid until its next update.
        g._gridCell = null;
        this._respawnGhost(g);
        continue;
      }

      g._gridCell = { cellX: g.cellX, cellY: g.cellY };

      // Collision check BEFORE movement (uses x,y from end of previous tick).
      // Threshold = tilesize = 28px (matches Ghost._tilesize in Lua).
      // Lua does not check that the player is still active here.
      if (Math.hypot(p.x - g.x, p.y - g.y) < ts) {
        if (effectiveState === 'frightened') {
          ghostsEatenThisTick.push(i);  // deactivate after ghost finishes its physics
        } else {
          p.isActive = false;
        }
      }

      // Ghost physics (runs even for ghosts about to be deactivated — matches Lua).
      const playerCell = p.isActive ? { x: p.cellX, y: p.cellY } : null;
      const playerDir  = p.isActive ? p.direction : 'idle';
      g.update(dt, this._ghostSpeed, effectiveState, playerCell, playerDir,
               () => this._nextDraw(1, this._invalidCells.length));
    }

    // Deactivate eaten ghosts after their physics step completed.
    for (const i of ghostsEatenThisTick) this._eatGhost(i);

    // ── Step 6: AutoPlayerPopulation:update ──
    if (!p.isActive) {
      // Caught (by a ghost this tick, or in its own move last tick) → replaced,
      // and the new player does not move until the next tick.
      this._catchCount++;
      this.events.push({ tick: this._tick, type: 'player_caught' });
      // player_caught_callback(): chasing + reposition_ghosts() (one draw each)
      this._ghostState = 'chasing';
      this._startStateTimer(this._chaseTime);
      const initGhosts = this._meta.init.ghosts;
      for (let j = 0; j < this._ghosts.length; j++) {
        const g = this._ghosts[j], ig = initGhosts[j], wasActive = g.isActive;
        this._setHome(g, j + 1);
        g.reset(ig.cell_x, ig.cell_y, this._randomValidDirection(ig.cell_x, ig.cell_y));
        g.isActive = wasActive;  // reposition() does not revive an eaten ghost
      }
      const vc = this._randomValidCell();
      p.reset(vc[0], vc[1], 'idle');
    } else {
      const seenGhosts = this._ghosts.map(g => g._gridCell).filter(Boolean);
      const seenPills  = this._pills.map(pl => pl._gridCell);
      p.computeANN(seenGhosts, seenPills, effectiveState, this._spl,
                   (lo, hi) => this._nextDraw(lo, hi));
      p.update(dt, this._playerSpeed);

      // grid:update_collision(player): whatever is registered in the player's cell.
      const here = c => c && c.cellX === p.cellX && c.cellY === p.cellY;
      for (const pill of this._pills) {
        // Pill.pills_active is shared: one pill in effect disables them all.
        if (here(pill._gridCell) && !this._pills.some(q => q.inEffect)) {
          this.events.push({ tick: this._tick, type: 'pill_eaten' });
          pill.startEffect(this._pillEffectTime);
          this._gotPill = true;  // step 2 of NEXT tick will trigger 'frightened'
        }
      }
      for (let i = 0; i < this._ghosts.length; i++) {
        if (!here(this._ghosts[i]._gridCell)) continue;
        if (effectiveState === 'frightened') this._eatGhost(i);
        else p.isActive = false;  // replaced on the next tick
      }
    }

    // ── Snapshot at END of full tick (matches Lua's snap_all() after gs.update()) ──
    if (cb) cb(this);

    return this;
  }

  step() {
    return this.stepWithSnapshot(null);
  }

  _eatGhost(i) {
    if (!this._ghosts[i].isActive) return;
    this._ghosts[i].isActive = false;
    this.events.push({ tick: this._tick, type: 'ghost_eaten', ghostIdx: i });
  }

  // grid:get_random_valid_direction(): open directions in up,down,left,right order.
  _randomValidDirection(cx, cy) {
    const open = this._grid.enabledDirections(cx, cy);
    const dirs = DIR_NAMES.filter(d => open[d]);
    return dirs[this._nextDraw(1, dirs.length) - 1];
  }

  // Reverse all active ghost directions (for state transitions with flip).
  _applyDirectionReversal() {
    for (const ghost of this._ghosts) {
      if (!ghost.isActive) continue;
      const rev = OPPOSITE[ghost._direction];
      if (rev) {
        ghost._direction = rev;  // Lua's flip_direction touches nothing else
      }
    }
  }

  reset() {
    const meta      = this._meta;
    const initGhosts = meta.init.ghosts;
    for (let i = 0; i < this._ghosts.length; i++) {
      const g = initGhosts[i];
      this._ghosts[i].reset(g.cell_x, g.cell_y, g.direction);
      this._setHome(this._ghosts[i], g.home);
      this._ghosts[i]._targetOffset = g.target_offset;
      this._ghosts[i]._tryOrder     = g.try_order;
    }
    const ip = meta.init.player;
    this._player.reset(ip.cell_x, ip.cell_y, ip.direction);
    this._player._nextDirection = ip.direction;
    this._player._enabledDirs = {};
    const initPills = meta.init.pills;
    for (let i = 0; i < this._pills.length; i++) {
      const p = initPills[i];
      this._pills[i].reset(p.cell_x, p.cell_y, p.x, p.y);
    }
    this._ghostState      = meta.init.ghost_state;
    this._startStateTimer(this._scatterTime);
    this._gotPill         = false;
    this._pillIsInEffect  = false;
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
