# =============================================================================
# hardware/syn - Week 5 physical estimates on NanGate45
#   make           : sv2v + Yosys area for crc32_core, siphash24_core, ivu_top
#   make orfs_src  : stage sources for OpenROAD-flow-scripts (place & route)
#   make orfs      : run the full ORFS flow in its Docker image (needs Docker)
# =============================================================================
LIB     := lib/NangateOpenCellLibrary_typical.lib
LIB_URL := https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/master/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib
RTL     := ../rtl/crc32_core.sv ../rtl/siphash24_core.sv ../rtl/ivu_top.sv

.PHONY: all area orfs_src orfs clean
all: area

$(LIB):
	@mkdir -p lib && curl -sSfL $(LIB_URL) -o $(LIB)

build/ivu_rtl.v: $(RTL)
	@mkdir -p build && sv2v $(RTL) > $@

area: $(LIB) build/ivu_rtl.v
	@mkdir -p reports netlists
	TOP=crc32_core     yosys -q -c synth_ng45.tcl
	TOP=siphash24_core yosys -q -c synth_ng45.tcl
	TOP=ivu_top PARAMS="FIFO_DEPTH 64 TAG_DEPTH 64" yosys -q -c synth_ng45.tcl
	python3 summarize.py

orfs_src: build/ivu_rtl.v
	cp build/ivu_rtl.v orfs/designs/src/ivu/ivu_rtl.v

ORFS_IMAGE ?= openroad/orfs:latest
orfs: orfs_src
	docker run --rm -v $(CURDIR)/orfs/designs/nangate45/ivu:/OpenROAD-flow-scripts/flow/designs/nangate45/ivu \
	  -v $(CURDIR)/orfs/designs/src/ivu:/OpenROAD-flow-scripts/flow/designs/src/ivu \
	  -v $(CURDIR)/orfs/results:/OpenROAD-flow-scripts/flow/results \
	  -v $(CURDIR)/orfs/reports:/OpenROAD-flow-scripts/flow/reports \
	  $(ORFS_IMAGE) bash -c "cd flow && make DESIGN_CONFIG=./designs/nangate45/ivu/config.mk"
	@echo "timing: orfs/reports/nangate45/ivu/base/6_finish.rpt   area: .../synth_stat.txt"

clean:
	rm -rf build reports netlists orfs/results orfs/reports
