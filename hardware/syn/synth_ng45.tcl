# Yosys TCL: synthesize $::env(TOP) onto the NanGate45 typical library.
yosys -import
set top   $::env(TOP)
set lib   lib/NangateOpenCellLibrary_typical.lib
read_verilog build/ivu_rtl.v     ;# produced by sv2v from ../rtl/*.sv
if {[info exists ::env(PARAMS)] && $::env(PARAMS) ne ""} {
  foreach {k v} $::env(PARAMS) { chparam -set $k $v $top }
}
synth -top $top -flatten
dfflibmap -liberty $lib
abc -liberty $lib -D 4000
opt_clean
tee -o reports/${top}_area.txt stat -liberty $lib
write_verilog -noattr netlists/${top}_ng45.v
