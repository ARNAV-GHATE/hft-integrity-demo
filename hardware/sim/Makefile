# =============================================================================
# Makefile - IVU hardware track
#
#   make cores                         # Week 2: CRC-32 / SipHash cores vs DPI-C model
#   make run TEST=ivu_smoke_test       # one UVM test (Verilator)
#   make run TEST=ivu_rand_test SEED=7 PLUSARGS=+ROUNDS=40
#   make latency                       # writes ../results/latency_cycles.csv
#   make regress                       # all tests x seeds -> ../results/regress_report.md
#   make bugs                          # bug-injection campaign -> ../results/bugs_report.md
#   make SIM=questa|vcs|xcelium run TEST=...
#   make synth                         # Yosys + NanGate45 cell area (see ../syn)
# =============================================================================

SIM      ?= verilator
TEST     ?= ivu_smoke_test
SEED     ?= 1
VERB     ?= UVM_LOW
PLUSARGS ?=
WAVES    ?= 0
BUG      ?=

VERILATOR ?= verilator
VL_UVM    ?= vl_uvm/uvm_pkg_all_v2020_3_1_nodpi.svh
VL_UVM_URL := https://raw.githubusercontent.com/verilator/verilator/v5.054/test_regress/t/uvm/uvm_pkg_all_v2020_3_1_nodpi.svh
DPI       := ../dpi/ivu_ref.c
LOGS      := logs
RUN_ARGS  := +UVM_TESTNAME=$(TEST) +UVM_VERBOSITY=$(VERB) +UVM_NO_RELNOTES $(PLUSARGS) \
             $(if $(filter 1,$(WAVES)),+WAVES,)
LOG       := $(LOGS)/$(TEST)_s$(SEED)$(if $(BUG),_$(BUG),).log
OBJ       := obj_ivu$(if $(BUG),_$(BUG),)
DEFINES   := $(if $(BUG),+define+$(BUG),)
SRCS      := $(shell find ../rtl ../tb ../dpi -name '*.sv' -o -name '*.c')

.PHONY: all cores build run latency regress bugs synth clean vl_uvm help
all: run

help:
	@sed -n '2,12p' Makefile

$(LOGS):
	@mkdir -p $(LOGS)

vl_uvm: $(VL_UVM)
$(VL_UVM):
	@mkdir -p $(dir $(VL_UVM))
	curl -sSfL $(VL_UVM_URL) -o $(VL_UVM)

# ---------------------------------------------------------------- Week 2 cores
cores: | $(LOGS)
	$(VERILATOR) --binary --timing -j 0 -Wno-fatal -Wno-lint -Wno-style --top-module tb_cores \
	  ../rtl/crc32_core.sv ../rtl/siphash24_core.sv ../tb/cores/tb_cores.sv $(DPI) \
	  --Mdir obj_cores -o Vtb_cores > obj_cores.build.log 2>&1 || (tail -30 obj_cores.build.log; exit 1)
	./obj_cores/Vtb_cores | tee $(LOGS)/tb_cores.log | grep -E "checks|PASSED|FAILED|MISMATCH"

# ---------------------------------------------------------------- UVM
ifeq ($(SIM),verilator)
build: $(OBJ)/Vtb_ivu
$(OBJ)/Vtb_ivu: $(VL_UVM) files_ivu.f $(SRCS)
	$(VERILATOR) --binary --timing --assert -j 0 -Wno-fatal -Wno-lint -Wno-style $(DEFINES) \
	  --top-module tb_ivu +incdir+verilator +incdir+$(dir $(VL_UVM)) $(VL_UVM) \
	  -f files_ivu.f $(DPI) -o Vtb_ivu --Mdir $(OBJ) > $(OBJ).build.log 2>&1 \
	  || (tail -40 $(OBJ).build.log; exit 1)
run: build | $(LOGS)
	./$(OBJ)/Vtb_ivu $(RUN_ARGS) +verilator+seed+$(SEED) 2>&1 | tee $(LOG)

else ifeq ($(SIM),questa)
build:
	vlib work && vlog -sv -timescale 1ns/1ps +acc $(DEFINES) -f files_ivu.f
run: build | $(LOGS)
	vsim -c tb_ivu -sv_seed $(SEED) $(RUN_ARGS) -sv_lib ivu_ref -coverage \
	  -do "coverage save -onexit cov_$(TEST)_$(SEED).ucdb; run -all; quit -f" | tee $(LOG)
	@echo "(compile ../dpi/ivu_ref.c into ivu_ref.so first: gcc -shared -fPIC -o ivu_ref.so $(DPI))"

else ifeq ($(SIM),vcs)
build:
	vcs -full64 -sverilog -ntb_opts uvm-1.2 -timescale=1ns/1ps -assert svaext \
	  -cm line+cond+fsm+tgl+assert -f files_ivu.f $(DPI) -o simv
run: build | $(LOGS)
	./simv $(RUN_ARGS) +ntb_random_seed=$(SEED) -cm line+cond+fsm+tgl+assert -cm_name $(TEST)_$(SEED) | tee $(LOG)

else ifeq ($(SIM),xcelium)
build:
	@true
run: | $(LOGS)
	xrun -64bit -sv -uvm -uvmhome CDNS-1.2 -timescale 1ns/1ps -f files_ivu.f $(DPI) \
	  -svseed $(SEED) -coverage all -covtest $(TEST)_$(SEED) $(RUN_ARGS) | tee $(LOG)
else
$(error Unknown SIM=$(SIM))
endif

# ---------------------------------------------------------------- Week 5/6
latency:
	$(MAKE) run TEST=ivu_latency_test PLUSARGS=+LAT_CSV=../results/latency_cycles.csv

regress:
	python3 ../scripts/regress.py --sim $(SIM) --seeds 3

bugs:
	python3 ../scripts/bugs.py --sim $(SIM)

synth:
	$(MAKE) -C ../syn

clean:
	rm -rf obj_* *.build.log $(LOGS) work simv* csrc *.ucdb xcelium.d xrun.* *.vcd
