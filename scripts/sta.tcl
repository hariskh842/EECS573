# -----------------------------------------------------------------------------
# sta.tcl - static timing + power estimate of the Yosys netlist (OpenSTA / OpenROAD)
#
# Environment (set by `make sta`):
#   STA_LIB       liberty file (sky130_fd_sc_hd TT, dont_use-marked copy)
#   STA_SRAM_LIB  timing stubs for the SRAM black boxes (scripts/sta_netlist.py)
#   STA_NETLIST   netlist with the stubs instantiated (netlist_sta.v)
#   STA_PERIOD    nominal clock period in ns (power is reported at this period)
#   STA_OUT       output directory
#   STA_ACT       default switching activity for power (toggles per cycle, e.g. 0.1)
#
# fmax is found by bisection on the clock period, not from period - WNS: the
# SRAM read data arrives after the falling clock edge (OpenRAM timing), so
# those paths get half a period and do not scale like full-cycle paths.
# The macro's own minimum period (1.791 ns) caps the result.
# Pre-layout: no wires, ideal clock, typical corner.
# -----------------------------------------------------------------------------
set lib      $::env(STA_LIB)
set sram_lib $::env(STA_SRAM_LIB)
set netlist  $::env(STA_NETLIST)
set nominal  $::env(STA_PERIOD)
set out      $::env(STA_OUT)
set act      $::env(STA_ACT)
set sram_min_period 1.791

read_liberty $lib
read_liberty $sram_lib
read_verilog $netlist
link_design rmsnorm_top

proc constrain {period} {
  create_clock -name clk -period $period [get_ports clk_i]
  set_input_delay  0 -clock clk [all_inputs -no_clocks]
  set_output_delay 0 -clock clk [all_outputs]
  set_load 0.005 [all_outputs]
}

proc wns {} {
  if {[catch {set w [sta::worst_slack -max]}]} {
    set w [expr {[sta::worst_slack_cmd max] * 1e9}]
  }
  return $w
}

# ---- power at the nominal period (comparable across design points) ----------
constrain $nominal
set wns_nominal [wns]
if {[catch {set tns_nominal [sta::total_negative_slack -max]}]} { set tns_nominal 0 }
set_power_activity -global -activity $act
report_power > $out/sta_power.rpt

# ---- minimum period by bisection --------------------------------------------
set lo 0.2
set hi [expr {$nominal > 2.0 ? 2.0 * $nominal : 20.0}]
constrain $hi
if {[wns] < 0} {
  puts "STA: design fails even at $hi ns"
  set tmin $hi
} else {
  for {set i 0} {$i < 16} {incr i} {
    set mid [expr {0.5 * ($lo + $hi)}]
    constrain $mid
    if {[wns] >= 0} { set hi $mid } else { set lo $mid }
  }
  set tmin $hi
}
set limiter "logic"
if {$tmin < $sram_min_period} {
  set tmin $sram_min_period
  set limiter "sram"
}
constrain $tmin
report_checks -path_delay max -digits 3 -fields {slew cap fanout} > $out/sta_timing.rpt
report_checks -path_delay min -digits 3 > $out/sta_hold.rpt

set fmax [expr {1000.0 / $tmin}]
set f [open $out/sta_summary.txt w]
puts $f "period_ns $nominal"
puts $f "wns_ns $wns_nominal"
puts $f "tns_ns $tns_nominal"
puts $f "min_period_ns $tmin"
puts $f "fmax_mhz $fmax"
puts $f "sram_limited [expr {$limiter eq "sram" ? 1 : 0}]"
puts $f "activity $act"
close $f
puts [format "STA: min period %.3f ns (fmax %.0f MHz, limited by %s); WNS %.3f ns at %g ns" \
      $tmin $fmax $limiter $wns_nominal $nominal]
exit
