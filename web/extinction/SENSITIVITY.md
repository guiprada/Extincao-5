# What the golden vectors actually catch

Measured by mutating a reference implementation and re-running the fixtures.
A green run means only what is listed as CAUGHT. Last measured 2026-12-21.

| mutation | b1_lifetime | nb4_lifetime | synthetic |
|---|---|---|---|
| none (control) | — | — | — |
| JS `if (input)` truthiness: input `0` takes the summation branch | missed | missed | **CAUGHT** |
| one weight perturbed by 1e-9 relative | missed | **CAUGHT** (2.1e-10) | **CAUGHT** |
| honour a disabled link instead of skipping it | missed | missed | **CAUGHT** |
| `Math.tanh` instead of the exp formula | tolerated | n/a | tolerated |

## Why the harvested fixtures are weak

- **`binary_step` quantizes.** `b1_lifetime`'s output neuron is `binary_step`,
  so all 32 vectors yield only `0` or `1` (28 zeros, 4 ones) and any upstream
  numerical error smaller than the distance to the threshold disappears. This
  is why every neuron's activation is recorded and compared, not just the
  output layer — that change took the detectable deviation from `0.000e+00`
  (invisible) to `6.9e-17` (visible).
- **The truthiness trap is invisible in a harvested genome.** An input neuron
  there has no incoming links, so the buggy branch sums to zero and produces
  `fn(0)` — the same value the correct branch gives for an input of 0. Only a
  genome with a link INTO an input neuron can detect it, and evolution never
  produces one. Hence `fixtures/synthetic/`.

## Why `Math.tanh` is tolerated on purpose

The deviation is ~1 ulp (measured 6.9e-17), under the 1e-12 epsilon. V8
implements `Math.exp` itself rather than calling the platform libm, so
bit-exact agreement between the browser and Lua is not achievable in general.
The epsilon is deliberate. `ann.js` still uses the exp formula, because
matching the reference beats being more accurate than it — it is simply not
enforceable by this test.

## Remaining gaps

- **No recurrent or disabled links in any harvested champion**, so those paths
  rest entirely on `fixtures/synthetic/`. (Both now exist in fresh runs — see
  below — but the archived champions predate the fix.)
- **`sigmoid`, `softplus`, `silu`, `tanh_lua` appear in no champion**; they are
  covered only by the synthetic genome.
- ~~**The browser has never run this.**~~ **Closed 2026-12-21:** the nine purged
  libraries are installed and `tools/anntest.sh` is green — **306 assertions, 0
  failed, max deviation 0.000e+00**. `ann.js` has executed as a file; the claim
  no longer rests on an independent reference implementation.
- ⛔ **The gate itself could not fail, and did not measure these.** Two defects,
  both found only by RUNNING it, both fixed 2026-12-21:
  `anntest.sh` grepped for `RESULT:` and `ALL TESTS PASSED`, literals that
  `--dump-dom` emits from the page's own script source — a `throw` on the first
  line printed "ALL TESTS PASSED" and exited 0 with zero assertions run. And
  `fixtures/manifest.json` omitted `synthetic`, the only fixture in the table
  below that catches anything, so the suite scored 173 instead of 306. The gate
  now parses interpolated digits and enforces a floor of 306.
  **The lesson stands on its own: this whole file is a sensitivity argument, and
  for two days the thing executing it could not tell a pass from a page that
  never ran.**

## A bug this found

Building the synthetic fixture surfaced `qpd/ann_neat.lua:114` —
`set_enabled(value)` was `self._enabled = value or true`, which in Lua can never
store `false`. So `add_neuron` never disabled the link it split and saved
genomes never round-tripped. Fixed, with tests. Before: **0 disabled links
across 111,641 saved**. After, in a fresh run: **634 disabled links and 634
hidden neurons, exactly 1:1** — one disable per split, as NEAT intends.
