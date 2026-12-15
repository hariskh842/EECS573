# -----------------------------------------------------------------------------
# RMSNorm ablation study - build flow
#
#   make flow         lint -> simulate -> (only if PASSED) synthesize   <-- start here
#   make sim          build the Verilator testbench
#   make run          build + run the testbench           (SEED=, RUN_ARGS=)
#   make trace        build with VCD tracing + run        -> $(BUILD)/wave.vcd
#   make lint         verilator --lint-only -Wall
#   make model        standalone C++ model accuracy sweep (no RTL)
#   make pdk          fetch SKY130 (sky130_fd_sc_hd) std-cell liberty (once)
#   make synth        Yosys synthesis to sky130hd: area (um^2) + logic depth
#                     (LIBERTY=none for generic gates, CLK_PERIOD_NS=10)
#   make synth-report re-print area/depth of the last synth for this config
#   make sta          optional: OpenSTA timing + vectorless power on the netlist
#   make show-config  print the active configuration
#   V=1               show full tool command lines;  NO_COLOR=1 disables colors
#   make clean
#
# Every hardware knob below is passed identically to Verilator (-G), the C++
# model/testbench (-D) and Yosys (chparam), and each configuration builds in
# its own directory, so sweeps never clobber each other:
#
#   make run NR_ITERS=2 LUT_ADDR_WIDTH=4
# -----------------------------------------------------------------------------

SHELL       := /bin/bash
.SHELLFLAGS := -o pipefail -c

# Quiet by default: long tool command lines are hidden. `make V=1` shows them.
V ?= 0
Q := $(if $(filter 1,$(V)),,@)

# Colored banners when stdout is a terminal (set NO_COLOR=1 to disable).
#   $(call banner,<ansi code>,<text>)   - text must not contain commas
banner = @if [ -t 1 ] && [ -z "$$NO_COLOR" ]; then printf '\033[$(1)m%s\033[0m\n' "$(2)"; else printf '%s\n' "$(2)"; fi
C_HEAD := 1;36
C_OK   := 1;32
C_BAD  := 1;31

# ---- hardware configuration (ablation knobs) --------------------------------
DATA_WIDTH     ?= 16
GAMMA_WIDTH    ?= 16
GAMMA_FRAC     ?= 12
OUT_WIDTH      ?= 16
OUT_FRAC       ?= 10
MAX_LEN        ?= 1024
MS_FRAC        ?= 16
MANT_FRAC      ?= 14
Y_FRAC         ?= 15
LUT_ADDR_WIDTH ?= 6
NR_ITERS       ?= 1
LUT_POLICY     ?= mid

# ---- design-space axes (see README "Design space") ---------------------------
#   RSQRT_IMPL     0 LUT+NR | 1 fast-inv-sqrt+NR | 2 piecewise-linear | 3 bit-serial
#   PWL_ADDR_WIDTH PWL segment index bits (2^n slots, 3/4 used)
#   GAMMA_EN       0 = gamma folded into the next layer (no gamma memory/multiplier)
#   LANES          elements per cycle (1, 2, 4, 8)
#   NUM_BUFS       1 = serialized load/normalize, 2 = double-buffered (rows overlap)
#   SQ_DROP        LSBs dropped from x before squaring (reduced-precision statistics)
RSQRT_IMPL     ?= 0
PWL_ADDR_WIDTH ?= 5
GAMMA_EN       ?= 1
LANES          ?= 1
NUM_BUFS       ?= 1
SQ_DROP        ?= 0

# ---- testbench-only ---------------------------------------------------------
IN_FRAC        ?= 8
SEED           ?= 1
RUN_ARGS       ?=
MODEL_ARGS     ?=

# ---- tools ------------------------------------------------------------------
VERILATOR ?= verilator
YOSYS     ?= yosys
PYTHON    ?= python3
CXX       ?= g++
NPROC     ?= $(shell nproc 2>/dev/null || echo 4)

# ---- standard-cell library (SkyWater SKY130, sky130_fd_sc_hd, TT 25C 1.8V) --
# `make pdk` fetches the sky130hd platform from OpenROAD-flow-scripts at a
# pinned revision into third_party/ (git-ignored) and writes a copy of the
# liberty with probe/lpflow cells marked dont_use (same list ORFS uses).
ORFS_REPO     ?= https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts.git
ORFS_REV      ?= 898576f04136ddd4f5f62e57b0c69c32d2b209ef
PDK_DIR       ?= $(ROOT)/third_party/orfs
SKY130_LIB_SRC = $(PDK_DIR)/flow/platforms/sky130hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
SKY130_LIB     = $(ROOT)/build/pdk/sky130_fd_sc_hd__tt_025C_1v80.dont_use.lib
SKY130_TIE     = sky130_fd_sc_hd__conb_1 HI LO

# ---- synthesis --------------------------------------------------------------
# LIBERTY      : liberty to map to (default sky130hd); LIBERTY=none -> generic gates
# CLK_PERIOD_NS: ABC delay target (sky130hd: ~10 ns is a comfortable target)
# SYNTH_BB_SRAM: 1 keeps row buffer / gamma memories as black boxes so the
#                report focuses on the datapath (0 = synthesise them into flops)
LIBERTY       ?= $(SKY130_LIB)
CLK_PERIOD_NS ?= 10
# SYN_GOAL: area  = default Yosys arithmetic (ripple adders), area-oriented
#           speed = Booth multipliers + Kogge-Stone adders; use with a tight
#                   CLK_PERIOD_NS (e.g. 5) so ABC maps, buffers and sizes for delay
SYN_GOAL ?= area
SYNTH_BB_SRAM ?= 1

# -----------------------------------------------------------------------------
CFG_TAG := dw$(DATA_WIDTH)_gw$(GAMMA_WIDTH)gf$(GAMMA_FRAC)_ow$(OUT_WIDTH)of$(OUT_FRAC)_len$(MAX_LEN)_ms$(MS_FRAC)_mf$(MANT_FRAC)_yf$(Y_FRAC)_lut$(LUT_ADDR_WIDTH)$(LUT_POLICY)_nr$(NR_ITERS)_rs$(RSQRT_IMPL)p$(PWL_ADDR_WIDTH)_g$(GAMMA_EN)_l$(LANES)b$(NUM_BUFS)_sq$(SQ_DROP)
ROOT    := $(abspath .)
BUILD   := $(ROOT)/build/$(CFG_TAG)
GEN     := $(BUILD)/gen

RTL_SRCS := \
  $(ROOT)/rtl/rmsnorm_pkg.sv \
  $(GEN)/rmsnorm_rsqrt_lut.sv \
  $(GEN)/rmsnorm_rsqrt_pwl.sv \
  $(ROOT)/rtl/rmsnorm_rsqrt_nr.sv \
  $(ROOT)/rtl/rmsnorm_rsqrt_pwl_eng.sv \
  $(ROOT)/rtl/rmsnorm_rsqrt_serial.sv \
  $(ROOT)/rtl/rmsnorm_rsqrt.sv \
  $(ROOT)/rtl/rmsnorm_sram.sv \
  $(ROOT)/rtl/rmsnorm_csr.sv \
  $(ROOT)/rtl/rmsnorm_core.sv \
  $(ROOT)/rtl/rmsnorm_top.sv

TB_SRCS := $(ROOT)/tb/tb_main.cpp
TB_HDRS := $(wildcard $(ROOT)/tb/*.h) $(wildcard $(ROOT)/model/*.h)

PARAM_NAMES := DataWidth GammaWidth GammaFrac OutWidth OutFrac MaxLen MsFrac MantFrac YFrac LutAddrWidth NrIters \
               RsqrtImpl PwlAddrWidth GammaEn Lanes NumBufs SqDrop
PARAM_VALS  := $(DATA_WIDTH) $(GAMMA_WIDTH) $(GAMMA_FRAC) $(OUT_WIDTH) $(OUT_FRAC) $(MAX_LEN) $(MS_FRAC) $(MANT_FRAC) $(Y_FRAC) $(LUT_ADDR_WIDTH) $(NR_ITERS) \
               $(RSQRT_IMPL) $(PWL_ADDR_WIDTH) $(GAMMA_EN) $(LANES) $(NUM_BUFS) $(SQ_DROP)
pairs = $(join $(addsuffix =,$(PARAM_NAMES)),$(PARAM_VALS))

VL_PARAMS := $(addprefix -G,$(pairs))

CFG_DEFINES := \
  -DCFG_DATA_WIDTH=$(DATA_WIDTH) -DCFG_GAMMA_WIDTH=$(GAMMA_WIDTH) -DCFG_GAMMA_FRAC=$(GAMMA_FRAC) \
  -DCFG_OUT_WIDTH=$(OUT_WIDTH) -DCFG_OUT_FRAC=$(OUT_FRAC) -DCFG_MAX_LEN=$(MAX_LEN) \
  -DCFG_MS_FRAC=$(MS_FRAC) -DCFG_MANT_FRAC=$(MANT_FRAC) -DCFG_Y_FRAC=$(Y_FRAC) \
  -DCFG_LUT_ADDR_WIDTH=$(LUT_ADDR_WIDTH) -DCFG_NR_ITERS=$(NR_ITERS) -DCFG_IN_FRAC=$(IN_FRAC) \
  -DCFG_RSQRT_IMPL=$(RSQRT_IMPL) -DCFG_PWL_ADDR_WIDTH=$(PWL_ADDR_WIDTH) -DCFG_GAMMA_EN=$(GAMMA_EN) \
  -DCFG_LANES=$(LANES) -DCFG_NUM_BUFS=$(NUM_BUFS) -DCFG_SQ_DROP=$(SQ_DROP)

CXX_INC := -I$(ROOT)/tb -I$(ROOT)/model -I$(GEN)

VL_FLAGS := --cc --exe --build -j $(NPROC) --top-module rmsnorm_top \
  --assert --x-assign unique --x-initial unique \
  -Wno-fatal \
  -CFLAGS "-O2 $(CFG_DEFINES) $(CXX_INC)"

.PHONY: all flow sim run trace lint model model-dump synth synth-report sta ppa pdk show-config clean clean-pdk lut

all: flow

# One-command flow for a configuration: lint, simulate, and synthesize only if
# the simulation passed. Knobs on the command line apply to every step, e.g.
#   make flow NR_ITERS=2
flow:
	$(call banner,$(C_HEAD),==== [1/3] lint   $(CFG_TAG))
	@$(MAKE) --no-print-directory lint
	$(call banner,$(C_HEAD),==== [2/3] simulate)
	@$(MAKE) --no-print-directory run
	@grep -q "TEST PASSED" $(BUILD)/sim.log || { \
	  if [ -t 1 ] && [ -z "$$NO_COLOR" ]; then printf '\033[1;31m%s\033[0m\n' "==== simulation FAILED - not synthesizing (see $(BUILD)/sim.log)"; \
	  else echo "==== simulation FAILED - not synthesizing (see $(BUILD)/sim.log)"; fi; exit 1; }
	$(call banner,$(C_OK),==== simulation PASSED)
	$(call banner,$(C_HEAD),==== [3/3] synthesize   ($(LIB_TAG)))
	@$(MAKE) --no-print-directory synth
	$(call banner,$(C_OK),==== flow done: lint clean / sim PASSED / synthesized)

show-config:
	@echo "CFG_TAG = $(CFG_TAG)"
	@echo "BUILD   = $(BUILD)"
	@echo "params  = $(pairs)"
	@echo "LIBERTY = $(LIBERTY)"
	@echo "SYN_DIR = $(SYN_DIR)"

# ---- generated LUT ----------------------------------------------------------
lut: $(GEN)/rmsnorm_rsqrt_lut.sv

$(GEN)/rmsnorm_rsqrt_lut.sv $(GEN)/rmsnorm_rsqrt_pwl.sv $(GEN)/rmsnorm_rsqrt_lut.h: $(ROOT)/scripts/gen_rsqrt_tables.py
	$(Q)$(PYTHON) $< --addr-width $(LUT_ADDR_WIDTH) --y-frac $(Y_FRAC) --policy $(LUT_POLICY) \
	  --pwl-addr-width $(PWL_ADDR_WIDTH) --out-dir $(GEN)

# ---- Verilator --------------------------------------------------------------
SIM_BIN   := $(BUILD)/obj/Vrmsnorm_top
TRACE_BIN := $(BUILD)/obj_trace/Vrmsnorm_top

sim: $(SIM_BIN)

$(SIM_BIN): $(RTL_SRCS) $(TB_SRCS) $(TB_HDRS)
	$(call banner,$(C_HEAD),building simulator (verilator))
	$(Q)$(VERILATOR) $(VL_FLAGS) $(VL_PARAMS) -Mdir $(BUILD)/obj $(RTL_SRCS) $(TB_SRCS) $(if $(filter 1,$(V)),,> $(BUILD)/verilator_build.log 2>&1 || { cat $(BUILD)/verilator_build.log; exit 1; })

$(TRACE_BIN): $(RTL_SRCS) $(TB_SRCS) $(TB_HDRS)
	$(VERILATOR) $(VL_FLAGS) --trace $(VL_PARAMS) -Mdir $(BUILD)/obj_trace $(RTL_SRCS) $(TB_SRCS)

run: $(SIM_BIN)
	$(Q)if [ -t 1 ] && [ -z "$$NO_COLOR" ]; then c=--color; else c=; fi; \
	cd $(BUILD) && $(SIM_BIN) --seed=$(SEED) --csv=$(BUILD)/results.csv $$c $(RUN_ARGS) +verilator+rand+reset+2 +verilator+seed+$(SEED) | tee $(BUILD)/sim.log

trace: $(TRACE_BIN)
	cd $(BUILD) && $(TRACE_BIN) --trace --quick --seed=$(SEED) --vcd=$(BUILD)/wave.vcd --csv=$(BUILD)/results_trace.csv $(RUN_ARGS)
	@echo "waveform: $(BUILD)/wave.vcd"

lint: $(GEN)/rmsnorm_rsqrt_lut.sv
	$(Q)out=$$($(VERILATOR) --lint-only -Wall --top-module rmsnorm_top $(VL_PARAMS) $(RTL_SRCS) 2>&1); st=$$?; \
	  echo "$$out" | grep -v -E "^- (V e r i l a t i o n|Verilator:)|^$$"; exit $$st
	$(call banner,$(C_OK),lint clean (verilator -Wall))

# ---- standalone model -------------------------------------------------------
MODEL_BIN := $(BUILD)/model_sweep

model: $(MODEL_BIN)
	$(MODEL_BIN) --seed=$(SEED) --csv=$(BUILD)/model_sweep.csv --rsqrt-csv=$(BUILD)/rsqrt_curve.csv $(MODEL_ARGS)

$(MODEL_BIN): $(ROOT)/model/model_sweep.cpp $(wildcard $(ROOT)/model/*.h) $(GEN)/rmsnorm_rsqrt_lut.h
	$(CXX) -O2 -std=c++17 -Wall -Wextra $(CFG_DEFINES) $(CXX_INC) $< -o $@

# ---- PDK --------------------------------------------------------------------
pdk: $(SKY130_LIB)

$(SKY130_LIB_SRC):
	$(Q)$(ROOT)/scripts/fetch_pdk.sh $(PDK_DIR) $(ORFS_REPO) $(ORFS_REV) sky130hd

$(SKY130_LIB): $(SKY130_LIB_SRC) $(ROOT)/scripts/mark_dont_use.py
	@mkdir -p $(dir $@)
	$(Q)$(PYTHON) $(ROOT)/scripts/mark_dont_use.py --in $< --out $@ \
	  --pattern 'sky130_fd_sc_hd__probe' --pattern 'sky130_fd_sc_hd__lpflow_'

# C++ model test vectors (used by scripts/llm/check_model.py)
DUMP_BIN := $(BUILD)/model_dump

model-dump: $(DUMP_BIN)
	$(Q)$(DUMP_BIN) --out=$(BUILD)/model_dump.txt

$(DUMP_BIN): $(ROOT)/model/model_dump.cpp $(wildcard $(ROOT)/model/*.h) $(GEN)/rmsnorm_rsqrt_lut.h
	$(Q)$(CXX) -O2 -std=c++17 -Wall -Wextra $(CFG_DEFINES) $(CXX_INC) $< -o $@

# ---- Yosys ------------------------------------------------------------------
ifeq ($(LIBERTY),none)
  SYN_LIB :=
  LIB_TAG := generic
  LIB_DESC := generic Yosys gates
else ifeq ($(LIBERTY),$(SKY130_LIB))
  SYN_LIB := $(SKY130_LIB)
  LIB_TAG := sky130hd_$(CLK_PERIOD_NS)ns
  LIB_DESC := sky130_fd_sc_hd  TT 25C 1.8V  target $(CLK_PERIOD_NS) ns
  SYN_TIE := --tie-cell "$(SKY130_TIE)" --abc-driver sky130_fd_sc_hd__buf_1 --abc-load 0.005
else
  SYN_LIB := $(LIBERTY)
  LIB_TAG := $(basename $(notdir $(LIBERTY)))_$(CLK_PERIOD_NS)ns
  LIB_DESC := $(notdir $(LIBERTY))  target $(CLK_PERIOD_NS) ns
endif

SYN_DIR := $(BUILD)/synth_$(LIB_TAG)$(if $(filter speed,$(SYN_GOAL)),_speed)
SYN_YS  := $(SYN_DIR)/synth.ys
CLK_PS  := $(shell awk 'BEGIN{printf "%d", $(CLK_PERIOD_NS)*1000}')

synth: $(RTL_SRCS) $(SYN_LIB)
	@mkdir -p $(SYN_DIR)
	$(Q)$(PYTHON) $(ROOT)/scripts/gen_yosys_script.py --out $(SYN_YS) --src $(RTL_SRCS) \
	  $(addprefix --param ,$(pairs)) $(if $(filter 1,$(SYNTH_BB_SRAM)),--define RMSNORM_SRAM_BLACKBOX) \
	  $(if $(SYN_LIB),--liberty $(SYN_LIB) --clock-ps $(CLK_PS)) $(SYN_TIE) --goal $(SYN_GOAL)
	$(call banner,$(C_HEAD),running yosys -> $(SYN_DIR)/yosys.log)
	$(Q)$(YOSYS) -q -l $(SYN_DIR)/yosys.log -s $(SYN_YS) || { echo "yosys failed - see $(SYN_DIR)/yosys.log"; exit 1; }
	@$(MAKE) --no-print-directory synth-report

# Re-print the last synthesis results for this configuration (no re-run).
synth-report:
	@$(PYTHON) $(ROOT)/scripts/synth_report.py --dir $(SYN_DIR) --clock-ns $(if $(SYN_LIB),$(CLK_PERIOD_NS),0) \
	  --tag $(CFG_TAG) --lib "$(LIB_DESC)"

# ---- OpenSTA (optional) -------------------------------------------------------
# Timing (fmax by period bisection) and vectorless power of the synthesized
# netlist, with the SRAM black boxes replaced by OpenRAM-derived timing stubs
# (scripts/sta_netlist.py). Uses a native OpenSTA `sta` if on PATH, otherwise
# the OpenROAD Docker image via scripts/sta_docker.sh (needs Docker running).
STA_CMD      ?= $(if $(shell command -v sta 2>/dev/null),sta -exit,$(ROOT)/scripts/sta_docker.sh)
STA_ACTIVITY ?= 0.1

sta:
	@if [ ! -s $(SYN_DIR)/netlist.v ]; then echo "no netlist - run 'make synth' first"; exit 1; fi
	$(call banner,$(C_HEAD),running STA -> $(SYN_DIR)/sta_*.rpt)
	$(Q)$(PYTHON) $(ROOT)/scripts/sta_netlist.py $(SYN_DIR)/netlist.v $(SYN_DIR)/netlist_sta.v $(SYN_DIR)/sram_stub.lib
	$(Q)STA_LIB=$(abspath $(SYN_LIB)) STA_SRAM_LIB=$(abspath $(SYN_DIR)/sram_stub.lib) \
	  STA_NETLIST=$(abspath $(SYN_DIR)/netlist_sta.v) STA_PERIOD=$(CLK_PERIOD_NS) STA_OUT=$(abspath $(SYN_DIR)) \
	  STA_ACT=$(STA_ACTIVITY) $(STA_CMD) $(ROOT)/scripts/sta.tcl > $(SYN_DIR)/sta.log 2>&1 || \
	  { tail -20 $(SYN_DIR)/sta.log; echo "STA failed - see $(SYN_DIR)/sta.log"; exit 1; }
	@$(PYTHON) $(ROOT)/scripts/synth_report.py --dir $(SYN_DIR) --clock-ns $(CLK_PERIOD_NS) --tag $(CFG_TAG) \
	  --lib "$(LIB_DESC)" --sta

# Timing + power without OpenSTA: scripts/ppa.py, a small NLDM static timing /
# vectorless power analyzer over the same liberty file and netlist (SRAMs get
# OpenRAM sky130 timing). Writes $(SYN_DIR)/ppa.json and ppa_timing.rpt.
PPA_ACTIVITY ?= 0.1
PPA_FREQ_MHZ ?= 100

ppa:
	@if [ ! -s $(SYN_DIR)/netlist.v ]; then echo "no netlist - run 'make synth' first"; exit 1; fi
	$(call banner,$(C_HEAD),timing + power -> $(SYN_DIR)/ppa.json)
	$(Q)$(PYTHON) $(ROOT)/scripts/ppa.py --lib $(SYN_LIB) --netlist $(SYN_DIR)/netlist.v \
	  --activity $(PPA_ACTIVITY) --freq-mhz $(PPA_FREQ_MHZ) --out $(SYN_DIR)

clean:
	rm -rf build

clean-pdk:
	rm -rf $(PDK_DIR) $(ROOT)/build/pdk
