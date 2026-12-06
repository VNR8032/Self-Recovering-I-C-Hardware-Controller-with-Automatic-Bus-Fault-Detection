# ---------------------------------------------------------------------------
# Out-of-context synthesis, for area and timing numbers.
#
# Out-of-context means no I/O buffers are inserted, so the report describes the
# logic rather than the pin ring of whatever board it lands on. That is the
# number worth quoting for a reusable core.
#
#   vivado -mode batch -source synth/synth.tcl -tclargs <top> <part>
# ---------------------------------------------------------------------------

set top  [lindex $argv 0]
set part [lindex $argv 1]
if {$top  eq ""} { set top  "spi_master" }
if {$part eq ""} { set part "xc7z020clg484-1" }

set outdir "build/synth"
file mkdir $outdir

read_verilog [glob rtl/*.v]
read_xdc synth/constraints.xdc

synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy none

report_utilization -file $outdir/${top}_utilization.rpt
report_timing_summary -delay_type max -max_paths 10 -file $outdir/${top}_timing.rpt

set period 10.0
set wns [get_property SLACK [get_timing_paths -max_paths 1 -delay_type max]]
if {$wns eq ""} { set wns 0 }
set fmax [expr {1000.0 / ($period - $wns)}]

puts "=========================================================="
puts [format "top    : %-16s part : %s" $top $part]
puts [format "slack  : %6.3f ns    Fmax : %6.1f MHz" $wns $fmax]
puts [format "LUTs   : %6d        FFs  : %6d" \
        [llength [get_cells -hier -filter {REF_NAME =~ LUT*}]] \
        [llength [get_cells -hier -filter {REF_NAME =~ FD*}]]]
puts "=========================================================="
