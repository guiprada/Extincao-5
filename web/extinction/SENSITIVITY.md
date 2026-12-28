# What the golden vectors actually catch

Measured by planting each mutation in `ann.js` and running **`tools/anntest.sh`
itself** — the real gate, one fixture at a time. A green run means only what is
listed as CAUGHT. Last measured 2026-12-21, at **1650 assertions**, control
deviation **0.000e+0** (bit-exact on every output AND every neuron activation).

| mutation | b1_lifetime | nb4_lifetime | synthetic |
|---|---|---|---|
| none (control) | — | — | — |
| JS `if (input)` truthiness: input `0` takes the summation branch | missed | missed | **CAUGHT** 2.1e-3 |
| one weight perturbed by 1e-9 relative | **CAUGHT** 1.2e-10 | **CAUGHT** 6.6e-10 | **CAUGHT** 8.0e-11 |
| honour a disabled link instead of skipping it | missed | missed | **CAUGHT** 1.3e-1 |
| `Math.tanh` instead of the exp formula | tolerated 2.2e-16 | tolerated | tolerated |

⛔ **An earlier version of this table was measured against a separate Python
reference implementation, not against this harness** — and that script compared
every neuron's activation while `test.html` compared only outputs. So the table
described a program that is not the gate. It is now measured against the gate.
The one row that changed: **b1_lifetime went from `missed` to CAUGHT** on the
perturbed weight, because activations are finally compared.

## Why the harvested fixtures are weak

- **`binary_step` quantizes.** `b1_lifetime`'s output neuron is `binary_step`,
  so all 32 vectors yield only `0` or `1` (28 zeros, 4 ones) and any upstream
  numerical error smaller than the distance to the threshold disappears.
  ⛔ **This document claimed that recording every neuron's activation solved
  that, and for two days it did not: the exporter wrote the `activations` array
  and `test.html` never read it.** Measured 2026-12-21 — with `b1_lifetime`
  alone and `tanh` perturbed by 1e-9, the gate reported *"40 passed, 0 failed,
  ALL TESTS PASSED"* and exited 0, with a visibly wrong hidden neuron. The
  comparison loop now exists; the same mutation yields 28 failures naming
  neuron 29, and that fixture went from 40 assertions to 488.
- **The truthiness trap is invisible in a harvested genome.** An input neuron
  there has no incoming links, so the buggy branch sums to zero and produces
  `fn(0)` — the same value the correct branch gives for an input of 0. Only a
  genome with a link INTO an input neuron can detect it, and evolution never
  produces one. Hence `fixtures/synthetic/`.

## Why `Math.tanh` is tolerated on purpose

The deviation is ~1 ulp (measured 2.220e-16 across all 1650 comparisons),
under the 1e-12 epsilon. V8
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
  libraries are installed and `tools/anntest.sh` is green — **1650 assertions, 0
  failed, max deviation 0.000e+0**. `ann.js` has executed as a file; the claim
  no longer rests on an independent reference implementation.
- ⛔ **The gate itself could not fail, and did not measure these.** Two defects,
  both found only by RUNNING it, both fixed 2026-12-21:
  `anntest.sh` grepped for `RESULT:` and `ALL TESTS PASSED`, literals that
  `--dump-dom` emits from the page's own script source — a `throw` on the first
  line printed "ALL TESTS PASSED" and exited 0 with zero assertions run. And
  `fixtures/manifest.json` omitted `synthetic`, the only fixture in the table
  below that catches anything, so the suite scored 173 instead of 306. THIRD, and
  worst: `test.html` never compared the recorded `activations` at all, so the
  sensitivity argument this whole file makes was not being executed — 1,344
  recorded values across the three fixtures went unread. The gate now parses
  interpolated digits, compares every activation, reports the max deviation, and
  enforces a floor of 1650.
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
