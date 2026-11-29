# ---------------------------------------------------------------------------
# synth.tcl -- out-of-context synthesis / implementation for one module
#
# Driven entirely from the command line so one script serves every target:
#
#   vivado -mode batch -source synth.tcl -tclargs <part> <top> <period> <mode> \
#          <src1> <src2> ...
#
#   period : target clock period in ns for the `clk` port (ignored for `comb`)
#   mode   : comb  -- purely combinational module (no clk port). A virtual
#                     clock and zero I/O delays are applied so the input->output
#                     path is timed; the report gives the logic delay and the
#                     number of logic levels, which is what Phase 1 estimated.
#            synth -- sequential module; stop after synthesis and report the
#                     post-synthesis (pre-route, optimistic) timing.
#            impl  -- sequential module; run opt/place/route and report the
#                     post-route timing. This is the honest Fmax number: it
#                     includes routing delay, which synthesis estimates ignore.
#
# Everything runs out-of-context: ports stay ports, no I/O buffers are
# inserted, so the numbers describe the logic itself rather than a chip's pads.
# Reports are written to the current directory; the wrapper copies them out.
# ---------------------------------------------------------------------------

set part   [lindex $argv 0]
set top    [lindex $argv 1]
set period [lindex $argv 2]
set mode   [lindex $argv 3]
set srcs   [lrange $argv 4 end]

puts "=== synth.tcl: part=$part top=$top period=$period mode=$mode ==="
puts "=== sources: $srcs ==="

foreach f $srcs {
  puts "    read: $f"
  read_verilog -sv $f
}

synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt

if {$mode eq "comb"} {
  # No clk port. Give the design a virtual clock and pin every input and
  # output to it with zero delay, so the combinational path is fully timed.
  create_clock -name vclk -period $period
  set_input_delay  -clock vclk 0 [all_inputs]
  set_output_delay -clock vclk 0 [all_outputs]
  report_utilization -file util.rpt
  report_timing -from [all_inputs] -to [all_outputs] \
                -max_paths 16 -path_type full_clock_expanded -file timing.rpt
  report_design_analysis -logic_level_distribution \
                -of_timing_paths [get_timing_paths -max_paths 1000 -slack_lesser_than 1e9] \
                -file logiclevels.rpt
} else {
  create_clock -name clk -period $period [get_ports clk]
  if {$mode eq "impl"} {
    opt_design
    place_design
    route_design
  }
  report_utilization -file util.rpt
  report_timing_summary -max_paths 10 -file timing.rpt
}

puts "=== synth.tcl: done ==="
