# Config mode: the configuration port writes the bitstream into the fabric's
# configuration latches, a frame at a time.
#
# Read after the target's SDC, which sets the clock, the I/O delays and the
# driving cell, and after fabric.sdc.

# The fabric computes nothing useful until it is configured, and the run modes
# time its logic. Taking its units out of timing also takes out its loops.
fabulous::disable_units
set_false_path -from [get_ports O_top*]
set_false_path -to [get_ports {I_top* T_top* A_config_C* B_config_C*}]

# A frame is written by the frame data register (FrameData, running along the
# rows) and a strobe (FrameStrobe, running down the columns) opening one column
# of latches. Both come from registers on CLK, and the strobe opens after the
# data has settled, so both are timed into the latches within a clock period.
# The latches have no clock of their own, so this is a path delay to their D
# and enable pins.
set clk_period [get_property [get_clocks clk] period]
set config_latches [all_registers -level_sensitive]
set_max_delay $clk_period -to [get_pins -of_objects $config_latches -filter "direction == input"]
