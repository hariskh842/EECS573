# RMSNorm Hardware Ablation Study (EECS 573)

A parameterized SystemVerilog RMSNorm accelerator whose blocks can be swapped
one at a time, plus everything needed to measure each variant:

- a **host-CPU Verilator testbench** that drives the unit over APB and AXI-Stream,
- a **bit-exact C++ golden model** (and a NumPy port, checked against it),
- a **Yosys** synthesis flow mapped to the **SkyWater SKY130** cells (`sky130_fd_sc_hd`),
- **experiment scripts** that run every design point and collect area, cycles,
  timing, power and accuracy, plus optional **LLM** (Qwen2.5-0.5B) and **OpenSTA** steps.

```
y_i = gamma_i * x_i / sqrt( mean(x^2) + eps )
```

---

## Quick start

Prerequisites: Verilator ≥ 5.0, Yosys ≥ 0.30 (re-checked with Verilator 5.036 and Yosys 0.70), Python 3 with `numpy`, and a
C++17 compiler. Optional: OpenSTA or
OpenROAD for timing/power, and `torch transformers datasets` for the LLM experiments.

```bash
# 0. Python packages (once). On Homebrew Python use a virtual environment:
python3 -m venv .venv && source .venv/bin/activate && pip install numpy
#    (run `source .venv/bin/activate` again in every new terminal)

# 1. Check every RTL variant still lints and passes simulation (~minutes)
scripts/run_points.py --verify

# 2. One configuration, step by step
make flow                              # lint -> simulate -> synthesize (if sim passed)
make flow RSQRT_IMPL=2 LANES=4         # any knob, any combination

# 3. The main design points, all steps -> results/points.csv
make pdk                                                    # once: SKY130 cell library
scripts/run_points.py --points paper --steps sim,synth,model --jobs 2
```

`--points all` runs every point (incl. precision axis E); `--points paper` is the
focused set of 22 points (`PAPER` in `experiments/design_points.py`).

Useful single targets: `make lint`, `make run`, `make synth`, `make synth-report`,
`make ppa`, `make model`, `make trace` (VCD), `make show-config`, `make sta` (optional).
`make V=1 ...` shows the full tool commands; `NO_COLOR=1` turns off colors.

---

## Reproducing our results

The tables we report are checked in under `results/`, so they can be inspected
without running anything:

```bash
scripts/summarize_results.py     # per-design table + headline numbers (standard library only)
```

| File | Contents | Produced by |
|---|---|---|
| `results/points.csv` | area (logic + modelled SRAM), cycles per row, elements per cycle, accuracy (SNR, worst error) for the 22 design points | area-driven run (step A below) |
| `results/points_speed.csv` | the same, plus clock (`ppa_fmax_mhz`), energy (`energy_pj_elem_n1024`), power and critical path, from timing-driven synthesis | timing-driven run (step B below) |
| `results/<point>/` | per-point simulation results (`sim_results.csv`), accuracy sweeps incl. statistics shortcuts (`model_sweep.csv`), 1/√ error curve (`rsqrt_curve.csv`), and the timing-driven run's synthesis summary and critical path (`synth_stat.txt`, `synth_summary.json`, `ppa_timing.rpt`) | step B |

To regenerate them from the RTL (Verilator, Yosys and a C++ compiler as in
[Quick start](#quick-start)):

```bash
make pdk                                   # once: SKY130 cell library (needs network)
scripts/run_points.py --verify             # optional sanity check: lint + quick sim of every variant

# A. Area-driven synthesis -> results/points.csv  (area, cycles, accuracy)
scripts/run_points.py --points paper --steps sim,synth,model --jobs 2 --fresh

# B. Timing-driven synthesis + timing/power -> results/points_speed.csv  (clock, energy)
scripts/run_points.py --points paper --goal speed --steps sim,synth,ppa,model --jobs 2 --fresh

scripts/summarize_results.py               # compare with the numbers below
```

Synthesis takes a few minutes per design point (up to about 17 minutes for the
double-buffered points in run B); with `--jobs 2` each run takes about an hour.
`--jobs` can be raised on machines with more cores and memory.

Expected headline numbers (`scripts/summarize_results.py` on the checked-in tables):

| Result | Value |
|---|---|
| SRAM share of baseline area (0.895 mm² total) | 85.2 % |
| Largest total-area change from any 1/√ engine (axis A) | 1.3 % |
| Total area change from γ folding (`d_nogamma`) | −45.0 % |
| Baseline end-to-end SNR, Gaussian rows | 71.2 dB |
| SNR with half-row statistics, Gaussian / outlier rows | 33.1 / 9.3 dB |
| 8 lanes: throughput × / area × | 7.71 / 1.36 |
| 2 row buffers: throughput × / area × | 2.00 / 1.43 |
| 8 lanes + 2 buffers: throughput × / area × | 15.42 / 1.79 |
| Clock over all 22 designs (timing-driven) | 66.2 – 77.5 MHz |
| Energy per element, baseline → 8 lanes + 2 buffers | 137.2 → 24.7 pJ |

We re-ran the flow from this repository with **Verilator 5.036** and
**Yosys 0.70** on macOS. Cycle counts are exact and match on any machine.
Accuracy can differ by a few tenths of a dB between platforms, because the random
test rows are drawn with the C++ standard library's distributions, which differ
between libstdc++ (Linux) and libc++ (macOS): the macOS re-run gives 71.2 dB and
33.1 dB as in the tables, and 9.5 dB instead of 9.3 dB for half-row statistics on
outlier rows. Areas, clock and energy come from synthesis and can shift slightly
with the Yosys/ABC version. For the baseline, the macOS re-run gives 131.7k µm²
logic vs 132.2k µm² in `results/points.csv`, and in the timing-driven run 75 MHz
and 138 pJ per element vs 71 MHz and 137 pJ in `results/points_speed.csv`, within
the 66–78 MHz spread that synthesis noise produces across our designs. The
conclusions rest on the ratios above.

A quick check of the baseline in both runs (about three minutes after `make pdk`):

```bash
scripts/run_points.py --points base --steps sim,synth,model --out /tmp/check.csv
scripts/run_points.py --points base --goal speed --steps sim,synth,ppa --out /tmp/speed.csv
scripts/summarize_results.py --area /tmp/check.csv --speed /tmp/speed.csv
```

Note that the `sim`, `model` and `ppa` steps also rewrite the per-point files in
`results/<point>/`; `git checkout results/` restores the checked-in versions.

Clock and energy are
pre-layout estimates from `scripts/ppa.py` (see [Synthesis and timing](#synthesis-and-timing)):
use them to compare designs, not as sign-off numbers. SRAM energy is not included.

---

## Design space

The baseline is the default value of every knob. Each design point in
`experiments/design_points.py` changes one axis (plus a few combined points).
All variants share the same APB/AXI-Stream interface and testbench.

| Axis | Knob (Makefile) | Values | Idea / source |
|---|---|---|---|
| **A** 1/√x unit | `RSQRT_IMPL` | `0` LUT seed + Newton-Raphson (baseline), `1` fast-inverse-sqrt seed + NR, `2` piecewise-linear, `3` bit-serial sqrt + division | TATAA, MIVE / HW approximations, I-BERT |
| | `LUT_ADDR_WIDTH`, `NR_ITERS`, `LUT_POLICY` | table size, iterations, seed choice | |
| | `PWL_ADDR_WIDTH` | PWL segments (2^n slots, 3/4 used) | |
| **B** statistics | `SQ_DROP` | LSBs rounded away before squaring | HAAN |
| | runtime `STAT_CFG`, `STAT_LEN` | strided subset / prefix of the row | HAAN, pRMSNorm |
| **C** dataflow | `LANES` | elements per cycle (1, 2, 4, 8) | LightningRMS, PICACHU |
| | `NUM_BUFS` | `1` load then normalize, `2` double-buffered row overlap | LightningRMS |
| **D** γ | `GAMMA_EN` | `0` = γ folded into the next layer (no γ memory or multiplier) | FlashNorm |
| **E** precision | `DATA_WIDTH`, `MS_FRAC`, `MANT_FRAC`, `Y_FRAC`, … | input and internal widths | |

What each 1/√m engine achieves (bit-exact model, worst case over m ∈ [1,4)):

| Engine | Worst rel. error | Bits | Latency | Hardware |
|---|---|---|---|---|
| LUT-64, no NR | 1.5e-2 | 6.0 | 5 | table |
| LUT-64 + 1 NR (baseline) | 3.7e-4 | 11.4 | 8 | table + shared multiplier |
| FISR + 1 NR | 1.8e-3 | 9.1 | 8 | subtractor + shared multiplier |
| FISR + 2 NR | 6.6e-5 | 13.9 | 11 | subtractor + shared multiplier |
| PWL, 24 segments | 6.7e-4 | 10.5 | 5 | coefficient table + 1 multiplier |
| Bit-serial | 6.1e-5 | 14.0 | ~38 | adders only |

(Latency is in cycles from the rsqrt start, including the 3-cycle normalisation front end.)

---

## Directory layout

```
rtl/
  rmsnorm_pkg.sv          register map, IDs
  rmsnorm_top.sv          top: APB slave + AXIS in/out (LANES wide) + irq
  rmsnorm_csr.sv          APB3 register file, config validation, status/irq
  rmsnorm_core.sv         load / stats / output engines over NUM_BUFS row buffers
  rmsnorm_rsqrt.sv        1/sqrt: normalisation front end + engine select
  rmsnorm_rsqrt_nr.sv     engine: LUT or FISR seed + Newton-Raphson
  rmsnorm_rsqrt_pwl_eng.sv engine: piecewise-linear
  rmsnorm_rsqrt_serial.sv engine: bit-serial sqrt + restoring division
  rmsnorm_sram.sv         1R1W sync RAM (black box in synthesis)
model/
  rmsnorm_model.h         bit-exact model of every variant, float references, metrics
  rmsnorm_cfg.h           configuration (-DCFG_* from the Makefile)
  rmsnorm_stimulus.h      input distributions, host-side row scaling
  model_sweep.cpp         accuracy sweep (+ statistics shortcuts, rsqrt error curve)
  model_dump.cpp          test vectors for cross-checking other model ports
tb/
  tb_main.cpp             CSR, directed, statistics, random tests + throughput bench
  rmsnorm_host.h          "firmware driver" over APB
  apb_master.h, axis.h    bus-functional models (AXIS with LANES per beat)
  sim.h, port_bits.h      cycle kernel, wide-port helpers
experiments/
  design_points.py        the ablation design points
scripts/
  run_points.py           run design points (lint/sim/synth/sta/model) -> results/
  gen_rsqrt_tables.py     LUT + PWL tables (SV, C++, JSON from one source)
  synth_report.py         readable synthesis/STA report, summary.json
  ppa.py                  static timing + vectorless power on the netlist (no OpenSTA)
  summarize_results.py    headline numbers from results/*.csv
  gen_yosys_script.py, fetch_pdk.sh, mark_dont_use.py, sta.tcl, sweep.py
  llm/llm_eval.py         LLM activations, activation error, perplexity
  llm/rmsnorm_fixed.py    NumPy port of the bit-exact model
  llm/check_model.py      NumPy model == C++ model, for every design point
results/                  our results (points.csv, points_speed.csv, per-point files);
                            regenerated by run_points.py
```

---

## Architecture

```
            APB3                ┌──────────────────────── rmsnorm_core ────────────────────────┐
Host CPU ─────────► rmsnorm_csr │  load engine ──► row buffers ──► output engine (4-stage pipe)│
         ◄── irq ──             │   Σ xs² (masked)   (NUM_BUFS)       x·r·γ, round, saturate   │
AXIS in (LANES/beat) ─────────► │        │                                 ▲                   │ ──► AXIS out
                                │        └──► stats engine: ms = Σ·(1/|S|)+ε ──► 1/√ (axis A)   │
                                └──────────────────────────────────────────────────────────────┘
```

* Each row buffer cycles FREE → STATS → READY → FREE. With `NUM_BUFS=2`, row i+1
  loads while row i is output, so steady-state throughput is about N/LANES + 15
  cycles per row instead of 2N/LANES.
* 1/|S| (S = elements used by the statistic) is computed on the host and written
  to `INV_LEN`, so the hardware has no divider.
* The rsqrt result is a mantissa plus an exponent folded into the output shift,
  so precision is independent of the input's dynamic range.
* With `GAMMA_EN=0` the output stage multiplies by 2^GammaFrac (a wire shift), so
  the γ memory and multiplier disappear. The host applies γ in the next layer.

### Number formats (defaults)

| Signal | Format | Knob(s) |
|---|---|---|
| x | signed 16-bit integer | `DATA_WIDTH` |
| γ | signed Q3.12 | `GAMMA_WIDTH`, `GAMMA_FRAC` |
| y | signed Q5.10, saturating, round-half-up | `OUT_WIDTH`, `OUT_FRAC` |
| 1/\|S\| | UQ1.31 (register) | — |
| mean+eps | unsigned, `MS_FRAC` fraction bits | `MS_FRAC` (even) |
| rsqrt mantissa in / out | UQ2.`MANT_FRAC` / UQ1.`Y_FRAC` | `MANT_FRAC`, `Y_FRAC` |

Constraint (checked at elaboration): `Y_FRAC + GAMMA_FRAC − OUT_FRAC − MS_FRAC/2 ≥ 1`.

### Register map (APB, byte offsets)

| Off | Name | Access | Description |
|---|---|---|---|
| 0x00 | CTRL | RW | [0] START (self-clearing), [1] IRQ_EN |
| 0x04 | STATUS | RO/W1C | [0] BUSY, [1] DONE (W1C), [2] ERR (W1C) |
| 0x08 | VEC_LEN | RW | elements per vector N, 1..MaxLen, multiple of LANES |
| 0x0C | INV_LEN | RW | round(2^31 / \|S\|) |
| 0x10 | EPS | RW | eps in x² units, MS_FRAC fraction bits |
| 0x14 | NUM_ROWS | RW | vectors per START |
| 0x18 | GAMMA_IDX | RW | gamma write pointer (element index) |
| 0x1C | GAMMA_DATA | WO | gamma[IDX] = data; IDX++ (PSLVERR if GAMMA_EN=0) |
| 0x20 | CYCLES | RO | cycles of the last job |
| 0x24 | DBG_RSQRT | RO | {shift[23:16], mant[15:0]} of the last row |
| 0x28 | HW_PARAMS0 | RO | {MsFrac, OutFrac, GammaFrac, DataWidth} |
| 0x2C | HW_PARAMS1 | RO | {log2 MaxLen, NrIters, LutAddrWidth, MantFrac} |
| 0x30 | HW_PARAMS2 | RO | {0, YFrac, OutWidth, GammaWidth} |
| 0x34 | ID | RO | 0x524D5302 |
| 0x38 | STAT_CFG | RW | [4:0] log2 of the subsampling stride |
| 0x3C | STAT_LEN | RW | elements used for statistics (0 = all) |
| 0x40 | HW_PARAMS3 | RO | {GammaEn[28], SqDrop[27:24], NumBufs, Lanes, RsqrtImpl} |
| 0x44 | HW_PARAMS4 | RO | {0, PwlAddrWidth} |

Element i contributes to the statistic iff `(STAT_LEN == 0 || i < STAT_LEN) && i % 2^STAT_CFG == 0`.

---

## Testbench

`Sim::step()` drives inputs, settles the combinational logic, samples handshakes
before the rising edge, then clocks. The APB BFM's calls block, so "firmware" like
`host.wait_done()` advances time for every component.

Every job checks, for every variant:
- each output element **bit-exact** against `rmsnorm_fixed()`
- TLAST placement per beat, output count, all input consumed, and AXIS stability under stall
- STATUS, W1C, irq, and `DBG_RSQRT` against the model's mantissa and shift

Tests: CSR (probe incl. HW_PARAMS3/4, every PSLVERR case, busy protection),
directed (constants, full scale, zeros/eps=0, spike, one/two beats, MaxLen,
back-pressure, TLAST error), **statistics** (strides 2/8, prefixes 1/2 and 1/8),
random (lengths, rows, distributions, throttling, strides), and a **throughput
bench**. The bench reports latency and steady-state cycles/row, measured as the
difference between 12-row and 4-row jobs.

---

## Experiments and metrics

`scripts/run_points.py` produces `results/points.csv` (one row per design point)
and per-point artefacts in `results/<point>/`:

| Column | Meaning | Step |
|---|---|---|
| `sim`, `sim_checks` | bit-exact verification | sim |
| `steady_cpr_n1024`, `elem_per_cycle_n1024`, `latency_n1024` | throughput / latency | sim |
| `area_um2`, `area_<module>`, `flops`, `cells` | SKY130 logic area (SRAM excluded) | synth |
| `sram_area_um2`, `mem_bits_*`, `total_area_um2` | memory area from the OpenRAM SKY130 macro model (23.3 µm²/bit, `experiments/area_model.py`); total = logic + SRAM | always / synth |
| `crit_ns`, `fmax_mhz` | ABC per-module delay estimate | synth |
| `sta_fmax_mhz`, `sta_power_w` | OpenSTA timing / vectorless power | sta (optional) |
| `snr_db_<dist>`, `rmse_lsb_<dist>`, `maxerr_lsb_<dist>` | datapath error vs. reference from the same integers | model |
| `e2e_snr_db_<dist>` | **end-to-end** SNR vs. real-valued inputs (host scales each row to full range) | model |
| `rsqrt_bits` | worst-case correct bits of the 1/√ engine | model |

Distributions: `uniform`, `gauss`, `outlier` (a few channels ~75× larger, as in
LLMs), `tiny`. `results/<point>/model_sweep.csv` also contains every statistics
shortcut (strides 2–16, prefixes 1/2–1/8).

### LLM experiments (optional)

```bash
pip install torch transformers datasets
python3 scripts/llm/check_model.py                         # NumPy model == C++ model
python3 scripts/llm/llm_eval.py activations                # real RMSNorm inputs of Qwen2.5-0.5B
python3 scripts/llm/llm_eval.py act-error --points all     # every point on real activations
python3 scripts/llm/llm_eval.py ppl --points base,A,D,E,X  # perplexity, all norms replaced
python3 scripts/llm/llm_eval.py ppl-stats                  # statistics shortcuts vs perplexity
```

Qwen2.5-0.5B's hidden size (896) fits `MAX_LEN=1024`. For LLM runs the output and
γ formats are widened (`--llm-overrides`, default `GAMMA_FRAC=10 OUT_WIDTH=24
OUT_FRAC=12`), because outlier channels normalize to |y| ≫ 32. Saturation is reported.

### Synthesis and timing

`make pdk` fetches the sky130hd platform from OpenROAD-flow-scripts at a pinned
commit and marks the probe and power-domain cells `dont_use`. `make synth` maps
to the TT corner with an ABC delay target (`CLK_PERIOD_NS`, default 10) and prints
a per-module table. Row/γ memories are black boxes (`SYNTH_BB_SRAM=1`).
`SYN_GOAL=speed` (or `run_points.py --goal speed`) switches to timing-driven
synthesis: Booth multipliers, Kogge–Stone adders and a 5 ns ABC target.

`make ppa` (the `ppa` step of `run_points.py`) runs `scripts/ppa.py`, our own
static timing and power estimate on the synthesized netlist, with no extra tools.
It reads the cell delay and power tables of the SKY130 liberty file, propagates
arrival times and slews through the flattened netlist (SRAM macros use OpenRAM
timing stubs), and reports the minimum clock period and its critical path
(`ppa_timing.rpt`). Power is vectorless: data nets toggle with activity
`PPA_ACTIVITY` (default 0.1), the clock every cycle; internal and switching energy
are summed per cycle, and energy per element is energy per cycle divided by the
simulated elements per cycle. The `fmax_mhz` column from `make synth` is ABC's
per-module estimate and is not used for results; use `ppa_fmax_mhz`.

`make sta` (optional) runs OpenSTA on the netlist for setup timing and vectorless
power. Example via OpenROAD's Docker image:
`make sta STA_CMD="docker run --rm -v $PWD:$PWD -w $PWD openroad/orfs:latest openroad -exit"`.

---

## Coding conventions

The RTL follows the lowRISC SystemVerilog style:

- `lower_snake_case` signals; `UpperCamelCase` parameters, localparams, and enum values
- port suffixes `_i`, `_o`; `_ni` for active-low inputs (`rst_ni`); registers `_q`/`_d`; enum types `_e`
- `always_ff` holds only register assignments; `always_comb` defaults every output at the top
- asynchronous active-low reset; memories are not reset
- instance names `u_<name>`, named port connections only, generate blocks named `g_<name>`
- parameters marked "Derived – do not override" are computed from the others
- simulation-only checks inside `` `ifndef SYNTHESIS ``; signals named `unused_*` are
  intentionally unused

Tool-compatibility choices: `parameter int`, fully qualified `pkg::name`, size casts
only with named widths (`Width'(x)`), and no structs, interfaces, or `unique case`.
These keep the code inside Yosys's SV subset.
