# RMSNorm Hardware Ablation Study (EECS 573)

A parameterized SystemVerilog RMSNorm accelerator with:

- a **host-CPU testbench** that drives the unit through a real bus protocol,
- a **bit-exact C++ golden model** plus a double-precision reference,
- a **Verilator** simulation flow, and
- a **Yosys** synthesis flow mapped to the **SkyWater SKY130** standard cells (`sky130_fd_sc_hd`),

all driven from one Makefile where each ablation knob is a single variable.

```
y_i = gamma_i * x_i / sqrt( mean(x^2) + eps )
```

---

## Quick start

Prerequisites: Verilator ≥ 5.0, Yosys ≥ 0.30 (older releases may reject some
SV casts), Python 3, and g++ (or clang++) with C++17.

```bash
make flow                  # lint -> simulate -> synthesize (only if sim PASSED)
make flow NR_ITERS=2       # same, for another configuration

make model                 # C++ model accuracy sweep (no RTL needed)
make run                   # build + run Verilator testbench (exit 1 on failure)
make run SEED=42 RUN_ARGS=--random=50
make trace                 # VCD in build/<cfg>/wave.vcd (open with GTKWave/Surfer)
make lint                  # verilator -Wall
make pdk                   # once: fetch the SKY130 cell library (~24 MB, git-ignored)
make synth                 # Yosys -> sky130_fd_sc_hd: area in um^2 + logic depth
make synth CLK_PERIOD_NS=5 # tighter ABC delay target
make synth LIBERTY=none    # generic Yosys gates (cell counts only)
make show-config
make flow V=1              # show full tool command lines (quiet by default)
NO_COLOR=1 make flow       # plain output (colors are only used on a terminal)

# change any knob on the command line; each config has its own build dir
make run NR_ITERS=2 LUT_ADDR_WIDTH=4

# sweep (model / sim / synth), summary in build/sweep_summary.csv
scripts/sweep.py --steps model,sim,synth --knob NR_ITERS=0,1,2 --knob LUT_ADDR_WIDTH=4,6
```

## Directory layout

```
rtl/
  rmsnorm_pkg.sv        register map, IDs
  rmsnorm_top.sv        top level: APB slave + AXIS in/out + irq
  rmsnorm_csr.sv        APB3 register file, config validation, status/irq
  rmsnorm_core.sv       sequencer, sum-of-squares, mean, output pipeline
  rmsnorm_rsqrt.sv      1/sqrt: normalise -> LUT seed -> Newton-Raphson
  rmsnorm_sram.sv       1R1W sync RAM (swap for a macro / blackbox in synth)
scripts/
  gen_rsqrt_lut.py      generates the seed LUT as SV *and* C++ (one source)
  sweep.py              ablation sweep driver
  fetch_pdk.sh          pinned sparse fetch of the sky130hd platform (OpenROAD-flow-scripts)
  mark_dont_use.py      marks probe/lpflow cells dont_use in a copy of the liberty
  gen_yosys_script.py   writes the Yosys script for a configuration
model/
  rmsnorm_cfg.h         config struct fed by -D from the Makefile
  rmsnorm_model.h       bit-exact model, float reference, error metrics
  rmsnorm_stimulus.h    input distributions (uniform/gauss/outlier/tiny)
  model_sweep.cpp       standalone accuracy sweep
tb/
  sim.h                 cycle kernel around the Verilated model
  apb_master.h          APB3 master BFM (host CPU bus port)
  axis.h                AXI-Stream source/sink with random throttling
  rmsnorm_host.h        "firmware driver": probe/configure/load/start/wait
  tb_main.cpp           CSR, directed and random tests
build/<config-tag>/     all generated files, binaries, logs, CSVs
  synth_sky130hd_10ns/  stat.txt (area), ltp.txt (depth), netlist.v, yosys.log  (make synth-report)
build/pdk/              liberty with dont_use marks
third_party/orfs/       fetched SKY130 platform files (git-ignored)
```

---

## Architecture

```
          APB3                    ┌──────────────── rmsnorm_core ─────────────────┐
Host ───────────► rmsnorm_csr ──► │ StLoad: x -> row_buf, acc += x²               │
CPU  ◄─── irq ───                 │ StMean: ms = acc·(1/N) + eps                  │
                                  │ StKick/StWait: r = rsqrt(ms)   (rmsnorm_rsqrt)│
AXIS in  ───────────────────────► │ StNorm: y = sat(round(x·r·γ))  4-stage pipe   │ ──► AXIS out
                                  └───────────────────────────────────────────────┘
```

* One element per cycle in and out; rows are processed back-to-back but **not
  overlapped** (load of row i+1 waits for the output of row i). Throughput is
  ≈ `2N + 10 + 3·NrIters` cycles per row with no back-pressure. Double-buffering is an obvious
  ablation axis.
* `1/N` is computed **on the host** and written to `INV_LEN`, so there is no
  divider in hardware.
* The rsqrt result is kept as **mantissa + exponent**, and the exponent is
  folded into the output shift, so precision doesn't depend on the input's
  dynamic range.
* The output pipeline stalls on `m_axis_tready`; SRAM reads are only issued
  when the pipeline advances, so read data stays valid during a stall.

### Number formats (defaults)

| Signal       | Format                                   | Knob(s)                    |
|--------------|------------------------------------------|----------------------------|
| x            | signed 16b integer                       | `DATA_WIDTH`               |
| γ            | signed Q3.12                             | `GAMMA_WIDTH`, `GAMMA_FRAC`|
| y            | signed Q5.10, saturating, round-half-up  | `OUT_WIDTH`, `OUT_FRAC`    |
| Σx²          | unsigned `2·DW + log2(MaxLen)` bits      | `MAX_LEN`                  |
| 1/N          | UQ1.31 (register)                        | —                          |
| mean+eps     | unsigned, `MS_FRAC` fraction bits        | `MS_FRAC` (even)           |
| rsqrt input  | UQ2.`MANT_FRAC` normalised mantissa      | `MANT_FRAC`                |
| rsqrt seed   | 2^`LUT_ADDR_WIDTH`-entry LUT             | `LUT_ADDR_WIDTH`, `LUT_POLICY` (mid/geo/minmax) |
| rsqrt result | UQ1.`Y_FRAC` × 2^-k                      | `Y_FRAC`, `NR_ITERS`       |

RMSNorm is scale-invariant in x, so x's fixed-point scaling only matters for
`eps`. The host converts a real `eps` using `IN_FRAC` (testbench-only, default
8): `EPS = round(eps · 2^(2·IN_FRAC + MS_FRAC))`.

Constraint (checked at elaboration): `Y_FRAC + GAMMA_FRAC − OUT_FRAC − MS_FRAC/2 ≥ 1`.

### Register map (APB, byte offsets)

| Off  | Name        | Access | Description                                     |
|------|-------------|--------|-------------------------------------------------|
| 0x00 | CTRL        | RW     | [0] START (self-clearing), [1] IRQ_EN           |
| 0x04 | STATUS      | RO/W1C | [0] BUSY, [1] DONE (W1C), [2] ERR (W1C)         |
| 0x08 | VEC_LEN     | RW     | elements per vector N, 1..MaxLen                |
| 0x0C | INV_LEN     | RW     | round(2^31/N)                                   |
| 0x10 | EPS         | RW     | eps in x² units, MS_FRAC fraction bits          |
| 0x14 | NUM_ROWS    | RW     | vectors per START                               |
| 0x18 | GAMMA_IDX   | RW     | gamma write pointer                             |
| 0x1C | GAMMA_DATA  | WO     | gamma[IDX] = data; IDX++                        |
| 0x20 | CYCLES      | RO     | cycles of the last job                          |
| 0x24 | DBG_RSQRT   | RO     | {shift[23:16], mant[15:0]} of the last row      |
| 0x28 | HW_PARAMS0  | RO     | {MsFrac, OutFrac, GammaFrac, DataWidth}         |
| 0x2C | HW_PARAMS1  | RO     | {log2 MaxLen, NrIters, LutAddrWidth, MantFrac}  |
| 0x30 | HW_PARAMS2  | RO     | {0, YFrac, OutWidth, GammaWidth}                |
| 0x34 | ID          | RO     | 0x524D5301                                      |

PSLVERR is returned for unmapped or misaligned addresses, writes to RO
registers, config or gamma writes while BUSY, START while BUSY, START with an
invalid VEC_LEN or NUM_ROWS, and GAMMA_DATA writes past MaxLen. ERR is set when
input TLAST does not line up with VEC_LEN.

### Host programming sequence

```
probe:     read ID, HW_PARAMS*            (TB checks they match the model config)
gamma:     GAMMA_IDX=0; N × GAMMA_DATA
config:    VEC_LEN=N; INV_LEN=round(2^31/N); EPS; NUM_ROWS
start:     CTRL = START | IRQ_EN
           ... data movers stream rows on s_axis / drain m_axis ...
wait:      poll STATUS.DONE   or   wait for irq_o
finish:    read CYCLES; STATUS = DONE|ERR (W1C)
```

---

## Testbench

`Sim::step()` drives inputs, settles the combinational logic, samples
handshakes *before* the rising edge, then clocks. Valid/ready transfers are
therefore counted exactly as the RTL sees them. The APB BFM's calls block, so a
"firmware" routine like `host.wait_done()` advances time for every component.

Checks per job:

- every output is **bit-exact** against `rmsnorm_fixed()`
- output TLAST placement, output count, all input consumed
- AXIS rule: output data stays stable while stalled
- STATUS (BUSY/DONE/ERR), W1C behaviour, irq deassertion
- `DBG_RSQRT` matches the model's mantissa and shift (catches internal-state errors)

Tests:

- **CSR:** ID/params probe, RW read-back, every PSLVERR case, busy protection
- **Directed:** constant, ±full-scale, zeros (eps=0 hits the rsqrt zero path),
  single spike, alternating, N=1, N=2, N=MaxLen, multi-row mixed
  distributions, heavy back-pressure with irq, injected TLAST error
- **Random:** random N/rows/distribution/throttling

`build/<cfg>/results.csv` holds per-test cycles plus error vs. the float
reference: max |e| in LSB, RMSE in LSB, bias, and SNR in dB. This is the
ablation data.

---

## Synthesis (SKY130)

`make pdk` fetches `flow/platforms/sky130hd` from
[OpenROAD-flow-scripts](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts)
at a pinned commit (`ORFS_REV` in the Makefile), so the whole team uses
identical files. It uses the typical corner `sky130_fd_sc_hd__tt_025C_1v80.lib`
(TT, 25 °C, 1.8 V) and writes a copy with the 36 probe and `lpflow`
(multi-power-domain) cells marked `dont_use`, the same list ORFS uses.

`make synth` then runs:

1. `read_liberty -lib`, `read_verilog -sv`, `hierarchy -chparam ...` (the same knobs as simulation)
2. `synth` (generic optimization, kept hierarchical so area is reported per module)
3. `dfflibmap` (flip-flops become sky130 cells, e.g. `dfrtp` for the async active-low reset)
4. `abc -liberty -D <CLK_PERIOD_NS·1000>` (logic mapped to sky130 cells with a delay target)
5. `hilomap` (constants tied to `conb_1`), `stat -liberty` (area in µm²), `ltp` (depth in cells)

ABC gets a constraint file (`buf_1` driver, 5 fF load, as in ORFS), so it also
buffers and sizes gates and prints a per-module delay estimate. `make synth`
ends with `scripts/synth_report.py`, which prints a table of cells, flops,
area and share per module. It also prints the worst ABC delay and an
estimated fmax (with ~0.5 ns allowed for flop clk-to-Q + setup), plus slack
against `CLK_PERIOD_NS`. The same numbers go to `summary.json`, which
`sweep.py` collects. ABC delay is per module with no wires or clock tree:
treat it as an estimate, not sign-off timing.

The row buffer and gamma memory stay black boxes by default (`SYNTH_BB_SRAM=1`),
because a real chip would use SRAM macros. Report their capacity separately.
`ltp` counts cells along the deepest path and is not a timing number. Real
delay and slack need static timing analysis (OpenSTA) on `netlist.v` with the
same liberty, which is not set up yet.

---

## Ablation knobs implemented so far

| Knob             | Affects                         | Default  |
|------------------|---------------------------------|----------|
| `NR_ITERS`       | rsqrt accuracy vs latency/area  | 1        |
| `LUT_ADDR_WIDTH` | seed accuracy vs LUT area       | 6        |
| `LUT_POLICY`     | seed choice (mid/geo/minmax)    | mid      |
| `MANT_FRAC`      | rsqrt mantissa precision        | 14       |
| `Y_FRAC`         | rsqrt result precision          | 15       |
| `MS_FRAC`        | mean-square truncation          | 16       |
| `DATA_WIDTH`     | input precision (8/12/16)       | 16       |
| `GAMMA_*`, `OUT_*` | γ and output formats          | Q3.12 / Q5.10 |
| `MAX_LEN`        | buffer depth / accumulator width| 1024     |

Model-only results at the defaults (`make model`) show an RMSE of about 0.29
LSB, which is at the output-quantization floor (1/√12). One NR iteration after
a 64-entry LUT is enough for these formats; with no NR the SNR falls to about
45 dB.

### Candidate axes to add next

1. **Lane parallelism** (P elements/cycle): adder-tree depth vs throughput.
2. **Row overlap / double buffering**: about 2× throughput for 2× buffer.
3. **Single-pass vs two-pass**: re-stream x from the host instead of buffering
   (trades SRAM for bandwidth).
4. **rsqrt method**: NR vs pure LUT+interpolation vs bit-serial vs
   "fast inverse sqrt"-style bit hack vs a float32 path.
5. **Mean computation**: host 1/N multiply vs power-of-two-only N (shift) vs a
   divider.
6. **Number system**: fixed-point vs bf16/fp16 datapath, or a block-FP accumulator.
7. **Rounding**: truncate vs round in the internal stages (currently internal
   steps truncate and only the output rounds).
8. **Fusion**: fold γ into the following matmul's weights (removes the γ
   multiplier and memory).

---

## Coding conventions

The RTL follows the lowRISC SystemVerilog style:

- `lower_snake_case` signals; `UpperCamelCase` parameters, localparams, and
  enum values
- port suffixes: `_i` input, `_o` output; `_ni` for active-low inputs (`rst_ni`)
- registers: `_q` current, `_d` next; enum types `_e`
- `always_ff` holds only register assignments; `always_comb` defaults every
  output at the top
- asynchronous active-low reset; memories are not reset
- instance names `u_<name>`, and named port connections only
- parameters marked "Derived – do not override" are computed from the others
- simulation-only checks go inside `` `ifndef SYNTHESIS ``

Tool-compatibility choices: `parameter int` rather than `int unsigned`,
fully qualified `pkg::name` rather than `import` inside modules, and no
structs, interfaces, or `unique case`. These keep the code inside Yosys's SV
subset.
