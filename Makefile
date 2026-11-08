# -----------------------------------------------------------------------------
# RMSNorm ablation study - build flow
#
#   make sim          build the Verilator testbench
#   make run          build + run the testbench           (SEED=, RUN_ARGS=)
#   make trace        build with VCD tracing + run        -> $(BUILD)/wave.vcd
#   make lint         verilator --lint-only -Wall
#   make model        standalone C++ model accuracy sweep (no RTL)
#   make synth        Yosys synthesis + area/depth report (LIBERTY= optional)
#   make show-config  print the active configuration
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

# ---- testbench-only ---------------------------------------------------------
IN_FRAC        ?= 8
SEED           ?= 1
RUN_ARGS       ?=

# ---- tools ------------------------------------------------------------------
VERILATOR ?= verilator
YOSYS     ?= yosys
PYTHON    ?= python3
CXX       ?= g++
NPROC     ?= $(shell nproc 2>/dev/null || echo 4)

# ---- synthesis --------------------------------------------------------------
# LIBERTY=/path/to/cells.lib maps to a real standard-cell library.
# SYNTH_BB_SRAM=1 keeps the row buffer / gamma memories as black boxes so the
# report focuses on the datapath (set 0 to synthesise them into flops).
LIBERTY       ?=
SYNTH_BB_SRAM ?= 1

# -----------------------------------------------------------------------------
CFG_TAG := dw$(DATA_WIDTH)_gw$(GAMMA_WIDTH)gf$(GAMMA_FRAC)_ow$(OUT_WIDTH)of$(OUT_FRAC)_len$(MAX_LEN)_ms$(MS_FRAC)_mf$(MANT_FRAC)_yf$(Y_FRAC)_lut$(LUT_ADDR_WIDTH)$(LUT_POLICY)_nr$(NR_ITERS)
ROOT    := $(abspath .)
BUILD   := $(ROOT)/build/$(CFG_TAG)
GEN     := $(BUILD)/gen

RTL_SRCS := \
  $(ROOT)/rtl/rmsnorm_pkg.sv \
  $(GEN)/rmsnorm_rsqrt_lut.sv \
  $(ROOT)/rtl/rmsnorm_rsqrt.sv \
  $(ROOT)/rtl/rmsnorm_sram.sv \
  $(ROOT)/rtl/rmsnorm_csr.sv \
  $(ROOT)/rtl/rmsnorm_core.sv \
  $(ROOT)/rtl/rmsnorm_top.sv

TB_SRCS := $(ROOT)/tb/tb_main.cpp
TB_HDRS := $(wildcard $(ROOT)/tb/*.h) $(wildcard $(ROOT)/model/*.h)

PARAM_NAMES := DataWidth GammaWidth GammaFrac OutWidth OutFrac MaxLen MsFrac MantFrac YFrac LutAddrWidth NrIters
PARAM_VALS  := $(DATA_WIDTH) $(GAMMA_WIDTH) $(GAMMA_FRAC) $(OUT_WIDTH) $(OUT_FRAC) $(MAX_LEN) $(MS_FRAC) $(MANT_FRAC) $(Y_FRAC) $(LUT_ADDR_WIDTH) $(NR_ITERS)
pairs = $(join $(addsuffix =,$(PARAM_NAMES)),$(PARAM_VALS))

VL_PARAMS := $(addprefix -G,$(pairs))
YS_PARAMS := $(foreach p,$(pairs),-chparam $(subst =, ,$(p)))

CFG_DEFINES := \
  -DCFG_DATA_WIDTH=$(DATA_WIDTH) -DCFG_GAMMA_WIDTH=$(GAMMA_WIDTH) -DCFG_GAMMA_FRAC=$(GAMMA_FRAC) \
  -DCFG_OUT_WIDTH=$(OUT_WIDTH) -DCFG_OUT_FRAC=$(OUT_FRAC) -DCFG_MAX_LEN=$(MAX_LEN) \
  -DCFG_MS_FRAC=$(MS_FRAC) -DCFG_MANT_FRAC=$(MANT_FRAC) -DCFG_Y_FRAC=$(Y_FRAC) \
  -DCFG_LUT_ADDR_WIDTH=$(LUT_ADDR_WIDTH) -DCFG_NR_ITERS=$(NR_ITERS) -DCFG_IN_FRAC=$(IN_FRAC)

CXX_INC := -I$(ROOT)/tb -I$(ROOT)/model -I$(GEN)

VL_FLAGS := --cc --exe --build -j $(NPROC) --top-module rmsnorm_top \
  --assert --x-assign unique --x-initial unique \
  -Wno-fatal \
  -CFLAGS "-O2 $(CFG_DEFINES) $(CXX_INC)"

.PHONY: all sim run trace lint model synth show-config clean lut

all: run

show-config:
	@echo "CFG_TAG = $(CFG_TAG)"
	@echo "BUILD   = $(BUILD)"
	@echo "params  = $(pairs)"

# ---- generated LUT ----------------------------------------------------------
lut: $(GEN)/rmsnorm_rsqrt_lut.sv

$(GEN)/rmsnorm_rsqrt_lut.sv $(GEN)/rmsnorm_rsqrt_lut.h: $(ROOT)/scripts/gen_rsqrt_lut.py
	$(PYTHON) $< --addr-width $(LUT_ADDR_WIDTH) --y-frac $(Y_FRAC) --policy $(LUT_POLICY) --out-dir $(GEN)

# ---- Verilator --------------------------------------------------------------
SIM_BIN   := $(BUILD)/obj/Vrmsnorm_top
TRACE_BIN := $(BUILD)/obj_trace/Vrmsnorm_top

sim: $(SIM_BIN)

$(SIM_BIN): $(RTL_SRCS) $(TB_SRCS) $(TB_HDRS)
	$(VERILATOR) $(VL_FLAGS) $(VL_PARAMS) -Mdir $(BUILD)/obj $(RTL_SRCS) $(TB_SRCS)

$(TRACE_BIN): $(RTL_SRCS) $(TB_SRCS) $(TB_HDRS)
	$(VERILATOR) $(VL_FLAGS) --trace $(VL_PARAMS) -Mdir $(BUILD)/obj_trace $(RTL_SRCS) $(TB_SRCS)

run: $(SIM_BIN)
	cd $(BUILD) && $(SIM_BIN) --seed=$(SEED) --csv=$(BUILD)/results.csv $(RUN_ARGS) +verilator+rand+reset+2 +verilator+seed+$(SEED) | tee $(BUILD)/sim.log

trace: $(TRACE_BIN)
	cd $(BUILD) && $(TRACE_BIN) --trace --quick --seed=$(SEED) --vcd=$(BUILD)/wave.vcd --csv=$(BUILD)/results_trace.csv $(RUN_ARGS)
	@echo "waveform: $(BUILD)/wave.vcd"

lint: $(GEN)/rmsnorm_rsqrt_lut.sv
	$(VERILATOR) --lint-only -Wall --top-module rmsnorm_top $(VL_PARAMS) $(RTL_SRCS)

# ---- standalone model -------------------------------------------------------
MODEL_BIN := $(BUILD)/model_sweep

model: $(MODEL_BIN)
	$(MODEL_BIN) --seed=$(SEED) --csv=$(BUILD)/model_sweep.csv

$(MODEL_BIN): $(ROOT)/model/model_sweep.cpp $(wildcard $(ROOT)/model/*.h) $(GEN)/rmsnorm_rsqrt_lut.h
	$(CXX) -O2 -std=c++17 -Wall -Wextra $(CFG_DEFINES) $(CXX_INC) $< -o $@

# ---- Yosys ------------------------------------------------------------------
SYN_DIR := $(BUILD)/synth
SYN_YS  := $(SYN_DIR)/synth.ys
YS_DEFS := $(if $(filter 1,$(SYNTH_BB_SRAM)),-DRMSNORM_SRAM_BLACKBOX)

synth: $(RTL_SRCS)
	@mkdir -p $(SYN_DIR)
	@{ \
	  echo "# auto-generated by Makefile"; \
	  echo "read_verilog -sv -DSYNTHESIS $(YS_DEFS) $(RTL_SRCS)"; \
	  echo "hierarchy -check -top rmsnorm_top $(YS_PARAMS)"; \
	  echo "synth -top rmsnorm_top"; \
	  if [ -n "$(LIBERTY)" ]; then \
	    echo "dfflibmap -liberty $(LIBERTY)"; \
	    echo "abc -liberty $(LIBERTY)"; \
	    echo "opt_clean"; \
	    echo "tee -o $(SYN_DIR)/stat.txt stat -liberty $(LIBERTY)"; \
	  else \
	    echo "tee -o $(SYN_DIR)/stat.txt stat"; \
	  fi; \
	  echo "write_verilog -noattr $(SYN_DIR)/netlist.v"; \
	  echo "flatten"; \
	  echo "tee -o $(SYN_DIR)/ltp.txt ltp -noff"; \
	} > $(SYN_YS)
	$(YOSYS) -q -l $(SYN_DIR)/yosys.log -s $(SYN_YS)
	@echo "---- area summary ($(SYN_DIR)/stat.txt) ----"
	@grep -E "^=== |Number of cells|Chip area" $(SYN_DIR)/stat.txt || true
	@echo "---- longest topological path ($(SYN_DIR)/ltp.txt) ----"
	@grep -i "longest" $(SYN_DIR)/ltp.txt || true

clean:
	rm -rf build
