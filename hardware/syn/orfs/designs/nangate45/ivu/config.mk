# OpenROAD-flow-scripts design config: IVU on NanGate45
# Copy orfs/designs/* into OpenROAD-flow-scripts/flow/designs/ and run:
#   make DESIGN_CONFIG=./designs/nangate45/ivu/config.mk
export DESIGN_NAME        = ivu_top
export DESIGN_NICKNAME    = ivu
export PLATFORM           = nangate45

# sv2v output of ../rtl/*.sv (see hardware/syn/Makefile: make orfs_src)
export VERILOG_FILES      = $(DESIGN_HOME)/src/ivu/ivu_rtl.v
export SDC_FILE           = $(DESIGN_HOME)/$(PLATFORM)/ivu/constraint.sdc

# Flop-based buffers: keep them small for the area study (one 512 B block in flight,
# 64 reference tags). A production IVU would use SRAM macros here.
export VERILOG_TOP_PARAMS = FIFO_DEPTH 64 TAG_DEPTH 64

export CORE_UTILIZATION   = 45
export PLACE_DENSITY      = 0.65
export ABC_AREA           = 0
