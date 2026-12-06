# 100 MHz target. Both cores are fully synchronous to a single clock, so this
# is the only constraint they need.
create_clock -period 10.000 -name clk [get_ports clk]

# Asynchronous assert / synchronous deassert reset, driven from elsewhere in
# the system; not timed against this clock.
set_false_path -from [get_ports rst_n]
